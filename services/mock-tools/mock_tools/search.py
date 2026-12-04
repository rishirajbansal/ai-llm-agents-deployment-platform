"""search_docs: Titan v2 embedding of the question + nearest chunks from pgvector.

Runs in its own VPC Lambda with its own role: bedrock:InvokeModel on the embedding model and rds-db:connect as
the read-only Postgres user (RAG_DB_USER, default rag_reader). Postgres login uses an IAM auth token (signed
locally, valid 15 minutes), so this function holds no database password at all.
"""

from __future__ import annotations

import json
import os

SEARCH_SQL = """
SELECT source, metadata->>'title' AS title, chunk_index, content,
       1 - (embedding <=> %(q)s::vector) AS score
FROM doc_chunks
ORDER BY embedding <=> %(q)s::vector
LIMIT %(k)s
"""

_conn = None
_bedrock = None


def _embed(text: str) -> list[float]:
    global _bedrock
    if _bedrock is None:
        import boto3
        from botocore.config import Config

        _bedrock = boto3.client("bedrock-runtime", config=Config(connect_timeout=5, read_timeout=30, retries={"max_attempts": 3}))
    body = json.dumps({"inputText": text, "dimensions": int(os.environ.get("EMBEDDING_DIMENSIONS", "1024")), "normalize": True})
    resp = _bedrock.invoke_model(modelId=os.environ.get("EMBEDDING_MODEL_ID", "amazon.titan-embed-text-v2:0"),
                                 body=body, contentType="application/json", accept="application/json")
    return json.loads(resp["body"].read())["embedding"]


def _connection():
    global _conn
    if _conn is None or _conn.closed:
        import boto3
        import psycopg

        host, port, user = os.environ["DATABASE_HOST"], int(os.environ.get("DATABASE_PORT", "5432")), os.environ.get("RAG_DB_USER", "rag_reader")
        token = boto3.client("rds").generate_db_auth_token(DBHostname=host, Port=port, DBUsername=user)
        _conn = psycopg.connect(host=host, port=port, user=user, password=token, dbname=os.environ.get("RAG_DB_NAME", "rag"),
                                sslmode="require", connect_timeout=10, autocommit=True, application_name="tool-search-docs")
    return _conn


def search_docs(query: str, k: int = 4, min_score: float = 0.2) -> dict:
    vec = "[" + ",".join(f"{x:.7g}" for x in _embed(query)) + "]"
    try:
        rows = _connection().execute(SEARCH_SQL, {"q": vec, "k": k}).fetchall()
    except Exception:
        global _conn
        _conn = None  # stale connection after a long idle: retry once with a fresh token
        rows = _connection().execute(SEARCH_SQL, {"q": vec, "k": k}).fetchall()
    hits = [{"source": r[0], "title": r[1], "chunk": r[2], "content": r[3], "score": round(float(r[4]), 3)} for r in rows]
    hits = [h for h in hits if h["score"] >= min_score]
    return {"results": hits} if hits else {"results": [], "note": "no relevant documents found"}
