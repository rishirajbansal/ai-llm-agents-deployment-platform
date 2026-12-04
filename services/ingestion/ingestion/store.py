"""pgvector storage for document chunks.

The RAG data lives in its own database (RAG_DB_NAME, default "rag") on the Phase 2 RDS instance, so the
LiteLLM tables and the document chunks never mix. The database, the vector extension and the table are
created on first use; the RDS master user is rds_superuser, which CREATE EXTENSION needs.
"""

from __future__ import annotations

import json
import os

SCHEMA_LOCK_ID = 4_204_2026  # pg_advisory_lock key: one cold start at a time runs the DDL


def vector_literal(vec: list[float]) -> str:
    return "[" + ",".join(f"{x:.7g}" for x in vec) + "]"


def iam_auth() -> bool:
    return os.environ.get("DATABASE_IAM_AUTH", "false").lower() == "true"


def _password() -> str:
    if iam_auth():
        # IAM database authentication: a token signed with the function's role (rds-db:connect on this
        # user only), valid 15 minutes. No password stored anywhere.
        import boto3

        return boto3.client("rds").generate_db_auth_token(
            DBHostname=os.environ["DATABASE_HOST"], Port=int(os.environ.get("DATABASE_PORT", "5432")),
            DBUsername=os.environ["DATABASE_USER"])
    if os.environ.get("DATABASE_PASSWORD"):
        return os.environ["DATABASE_PASSWORD"]
    import boto3

    arn = os.environ["DATABASE_PASSWORD_SECRET_ARN"]
    return boto3.client("secretsmanager").get_secret_value(SecretId=arn)["SecretString"]


def conninfo(dbname: str | None = None) -> dict:
    return {
        "host": os.environ["DATABASE_HOST"],
        "port": int(os.environ.get("DATABASE_PORT", "5432")),
        "user": os.environ["DATABASE_USER"],
        "password": _password(),
        "dbname": dbname or os.environ.get("RAG_DB_NAME", "rag"),
        "sslmode": os.environ.get("DATABASE_SSLMODE", "require"),
        "connect_timeout": 10,
    }


def ensure_database(dbname: str, admin_db: str | None = None) -> None:
    """CREATE DATABASE if missing (it can't run inside a transaction, hence autocommit)."""
    import psycopg
    from psycopg import errors

    admin = conninfo(admin_db or os.environ.get("DATABASE_ADMIN_DB", "postgres"))
    with psycopg.connect(**admin, autocommit=True) as conn:
        if conn.execute("SELECT 1 FROM pg_database WHERE datname = %s", (dbname,)).fetchone():
            return
        try:
            conn.execute(f'CREATE DATABASE "{dbname}"')
        except errors.DuplicateDatabase:
            pass  # another cold start won the race


def schema_sql(dimensions: int) -> list[str]:
    return [
        "CREATE EXTENSION IF NOT EXISTS vector",
        f"""CREATE TABLE IF NOT EXISTS doc_chunks (
              id          bigserial PRIMARY KEY,
              source      text        NOT NULL,
              etag        text,
              chunk_index int         NOT NULL,
              content     text        NOT NULL,
              embedding   vector({dimensions}) NOT NULL,
              metadata    jsonb       NOT NULL DEFAULT '{{}}',
              ingested_at timestamptz NOT NULL DEFAULT now(),
              UNIQUE (source, chunk_index))""",
        # HNSW + cosine distance: Titan vectors are normalised, so cosine ranks like dot product.
        "CREATE INDEX IF NOT EXISTS doc_chunks_embedding_hnsw ON doc_chunks USING hnsw (embedding vector_cosine_ops)",
        "CREATE INDEX IF NOT EXISTS doc_chunks_source ON doc_chunks (source)",
    ]


class PgVectorStore:
    def __init__(self, dimensions: int, dbname: str | None = None):
        self.dimensions = dimensions
        self.dbname = dbname or os.environ.get("RAG_DB_NAME", "rag")
        self._conn = None

    def connect(self):
        import psycopg

        if self._conn is None or self._conn.closed:
            # With IAM auth the least-privilege user can't run DDL: the bootstrap Lambda owns the schema.
            manage_schema = not iam_auth()
            if manage_schema:
                ensure_database(self.dbname)
            self._conn = psycopg.connect(**conninfo(self.dbname))
            if manage_schema:
                with self._conn.transaction():
                    self._conn.execute("SELECT pg_advisory_xact_lock(%s)", (SCHEMA_LOCK_ID,))
                    for stmt in schema_sql(self.dimensions):
                        self._conn.execute(stmt)
        return self._conn

    def current_etag(self, source: str) -> str | None:
        row = self.connect().execute("SELECT etag FROM doc_chunks WHERE source = %s LIMIT 1", (source,)).fetchone()
        self._conn.commit()
        return row[0] if row else None

    def replace_document(self, source: str, etag: str | None, chunks: list[str], vectors: list[list[float]], metadata: dict) -> int:
        """Swap all chunks of one document atomically: readers see the old or the new version, never half."""
        conn = self.connect()
        with conn.transaction():
            conn.execute("DELETE FROM doc_chunks WHERE source = %s", (source,))
            with conn.cursor() as cur:
                cur.executemany(
                    "INSERT INTO doc_chunks (source, etag, chunk_index, content, embedding, metadata) "
                    "VALUES (%s, %s, %s, %s, %s::vector, %s::jsonb)",
                    [(source, etag, i, c, vector_literal(v), json.dumps(metadata)) for i, (c, v) in enumerate(zip(chunks, vectors))],
                )
        return len(chunks)

    def delete_document(self, source: str) -> int:
        conn = self.connect()
        with conn.transaction():
            return conn.execute("DELETE FROM doc_chunks WHERE source = %s", (source,)).rowcount
