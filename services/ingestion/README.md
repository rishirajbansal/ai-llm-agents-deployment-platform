# ingestion

S3 upload -> chunks -> Titan Text Embeddings V2 -> pgvector. Runs as a Lambda (python3.13, arm64, in the VPC),
triggered by S3 events on the docs bucket (infra/modules/rag-ingestion).

- Formats: `.md`, `.txt`, `.html`, `.pdf` (pypdf). Others are skipped.
- Chunking: paragraphs, then sentences, packed to `CHUNK_CHARS` (2000, ~500 tokens) with `CHUNK_OVERLAP` (200).
- Embeddings: `amazon.titan-embed-text-v2:0`, 1024 dimensions, normalised; a few parallel calls with adaptive retries.
- Storage: database `rag`, table `doc_chunks` (`vector(1024)`, HNSW cosine index), created on first run.
  A document's chunks are replaced in one transaction; an unchanged ETag is skipped; a deleted object deletes its chunks.

```
make kb-upload          # sync data/kb/ to the bucket
make ingestion-logs     # one JSON line per document: {"source", "status", "chunks", "seconds"}
make ingestion-test     # unit tests (S3 in moto, fake Bedrock, fake store)
make ingestion-package  # Lambda zip with Linux arm64 wheels (needed before terraform plan)
```
