# rag-ingestion module

S3 bucket -> Lambda (VPC, python3.13 arm64) -> Titan Text Embeddings V2 -> `doc_chunks` (pgvector, HNSW cosine)
in database `rag` on the Phase 2 RDS instance.

- `ObjectCreated` re-ingests a document (all its chunks replaced in one transaction; unchanged ETag is skipped).
- `ObjectRemoved` deletes its chunks.
- Package: `make ingestion-package` builds `infra/envs/<env>/.build/ingestion.zip` with Linux arm64 wheels
  (psycopg binary, pypdf). The function refuses to plan without it.
- `reserved_concurrency` (off by default) caps parallel runs for bulk uploads; it needs an account Lambda limit above 10.
