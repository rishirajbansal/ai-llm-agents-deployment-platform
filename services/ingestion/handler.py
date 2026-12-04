"""S3 -> chunks -> Titan v2 embeddings -> pgvector.

Triggered by S3 event notifications on the docs bucket:
  ObjectCreated:*  extract text, chunk, embed, replace the document's rows (skipped if the ETag is unchanged)
  ObjectRemoved:*  delete the document's rows
Each document is one "source" (s3://bucket/key); re-uploading a file replaces its chunks atomically.
"""

from __future__ import annotations

import json
import logging
import os
import time
import urllib.parse

from ingestion.chunking import chunk_text, extract_text, is_supported
from ingestion.embeddings import TitanEmbedder

log = logging.getLogger()
log.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

MAX_OBJECT_BYTES = int(os.environ.get("MAX_OBJECT_BYTES", str(20 * 1024 * 1024)))
CHUNK_CHARS = int(os.environ.get("CHUNK_CHARS", "2000"))
CHUNK_OVERLAP = int(os.environ.get("CHUNK_OVERLAP", "200"))

# Created once per execution environment and reused across invocations.
_s3 = None
_embedder = None
_store = None


def deps():
    global _s3, _embedder, _store
    if _s3 is None:
        import boto3

        _s3 = boto3.client("s3")
    if _embedder is None:
        _embedder = TitanEmbedder()
    if _store is None:
        from ingestion.store import PgVectorStore

        _store = PgVectorStore(dimensions=_embedder.dimensions)
    return _s3, _embedder, _store


def ingest_object(bucket: str, key: str, s3, embedder, store) -> dict:
    source = f"s3://{bucket}/{key}"
    if not is_supported(key):
        return {"source": source, "status": "skipped", "reason": "unsupported file type"}

    head = s3.head_object(Bucket=bucket, Key=key)
    etag = head["ETag"].strip('"')
    if head["ContentLength"] > MAX_OBJECT_BYTES:
        return {"source": source, "status": "skipped", "reason": f"larger than {MAX_OBJECT_BYTES} bytes"}
    if store.current_etag(source) == etag:
        return {"source": source, "status": "unchanged"}

    started = time.monotonic()
    body = s3.get_object(Bucket=bucket, Key=key, IfMatch=head["ETag"])["Body"].read()
    chunks = chunk_text(extract_text(key, body), CHUNK_CHARS, CHUNK_OVERLAP)
    if not chunks:
        store.delete_document(source)
        return {"source": source, "status": "empty"}

    vectors = embedder.embed_many(chunks)
    title = key.rsplit("/", 1)[-1]
    n = store.replace_document(source, etag, chunks, vectors, {"bucket": bucket, "key": key, "title": title})
    return {"source": source, "status": "ingested", "chunks": n, "seconds": round(time.monotonic() - started, 2)}


def lambda_handler(event, context=None):
    s3, embedder, store = deps()
    results = []
    for record in event.get("Records", []):
        name = record.get("eventName", "")
        bucket = record["s3"]["bucket"]["name"]
        key = urllib.parse.unquote_plus(record["s3"]["object"]["key"])  # S3 URL-encodes keys in events
        if name.startswith("ObjectRemoved"):
            deleted = store.delete_document(f"s3://{bucket}/{key}")
            result = {"source": f"s3://{bucket}/{key}", "status": "deleted", "chunks": deleted}
        else:
            result = ingest_object(bucket, key, s3, embedder, store)
        log.info(json.dumps(result))
        results.append(result)
    return {"results": results}
