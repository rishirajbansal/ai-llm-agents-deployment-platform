import io
import json

import boto3
import pytest
from moto import mock_aws

import handler
from ingestion.chunking import chunk_text, extract_text, is_supported
from ingestion.embeddings import TitanEmbedder
from ingestion.store import schema_sql, vector_literal


# ---------------------------------------------------------------- chunking


def test_short_text_is_one_chunk():
    assert chunk_text("Hello world.\n\n\n\nSecond   paragraph.") == ["Hello world.\n\nSecond paragraph."]
    assert chunk_text("   ") == []


def test_chunks_respect_max_and_overlap():
    paras = [f"Paragraph {i}. " + "word " * 60 for i in range(40)]
    chunks = chunk_text("\n\n".join(paras), max_chars=800, overlap_chars=100)
    assert len(chunks) > 5
    assert all(len(c) <= 800 for c in chunks)
    for prev, nxt in zip(chunks, chunks[1:]):  # each chunk begins with words from the end of the previous one
        assert nxt.split("\n\n")[0].strip()[:20] in prev


def test_giant_sentence_is_hard_cut():
    chunks = chunk_text("x" * 5000, max_chars=1000, overlap_chars=0)
    assert all(len(c) <= 1000 for c in chunks) and "".join(chunks).replace("\n", "") == "x" * 5000


def test_overlap_must_be_smaller():
    with pytest.raises(ValueError):
        chunk_text("abc", max_chars=100, overlap_chars=100)


def test_extract_html_and_types():
    html = b"<html><style>p{}</style><body><h1>Refunds</h1><p>Within 30 days.</p><script>x()</script></body></html>"
    text = extract_text("a/b.HTML", html)
    assert "Refunds" in text and "30 days" in text and "x()" not in text and "p{}" not in text
    assert is_supported("x.pdf") and is_supported("Y.MD") and not is_supported("z.zip")


def test_extract_pdf():
    from pypdf import PdfWriter

    buf = io.BytesIO()
    w = PdfWriter()
    w.add_blank_page(width=200, height=200)
    w.write(buf)
    assert extract_text("blank.pdf", buf.getvalue()).strip() == ""


# ---------------------------------------------------------------- embeddings / store helpers


class FakeBedrock:
    def __init__(self):
        self.calls = []

    def invoke_model(self, modelId, body, contentType, accept):
        req = json.loads(body)
        self.calls.append((modelId, req))
        vec = [0.0] * req["dimensions"]
        vec[len(req["inputText"]) % req["dimensions"]] = 1.0
        return {"body": io.BytesIO(json.dumps({"embedding": vec}).encode())}


def test_titan_request_shape():
    fake = FakeBedrock()
    emb = TitanEmbedder(client=fake, model_id="amazon.titan-embed-text-v2:0", dimensions=256)
    vecs = emb.embed_many(["a", "bb", "ccc"])
    assert len(vecs) == 3 and all(len(v) == 256 for v in vecs)
    model, req = fake.calls[0]
    assert model == "amazon.titan-embed-text-v2:0" and req["normalize"] is True and req["dimensions"] == 256


def test_schema_and_vector_literal():
    sql = "\n".join(schema_sql(1024))
    assert "vector(1024)" in sql and "hnsw" in sql and "vector_cosine_ops" in sql
    assert vector_literal([0.5, -1.0, 1e-9]) == "[0.5,-1,1e-09]"


# ---------------------------------------------------------------- handler, with S3 in moto


class FakeStore:
    def __init__(self):
        self.docs = {}

    def current_etag(self, source):
        return self.docs.get(source, {}).get("etag")

    def replace_document(self, source, etag, chunks, vectors, metadata):
        assert len(chunks) == len(vectors)
        self.docs[source] = {"etag": etag, "chunks": chunks, "metadata": metadata}
        return len(chunks)

    def delete_document(self, source):
        return len(self.docs.pop(source, {}).get("chunks", []))


@pytest.fixture
def env(monkeypatch):
    with mock_aws():
        monkeypatch.setenv("AWS_DEFAULT_REGION", "us-east-1")
        s3 = boto3.client("s3", region_name="us-east-1")
        s3.create_bucket(Bucket="docs")
        store = FakeStore()
        monkeypatch.setattr(handler, "_s3", s3)
        monkeypatch.setattr(handler, "_embedder", TitanEmbedder(client=FakeBedrock(), dimensions=64))
        monkeypatch.setattr(handler, "_store", store)
        yield s3, store


def event(name, key):
    return {"Records": [{"eventName": name, "s3": {"bucket": {"name": "docs"}, "object": {"key": key}}}]}


def test_ingest_update_skip_and_delete(env):
    s3, store = env
    s3.put_object(Bucket="docs", Key="policies/refund policy.md", Body=("Refunds are issued within 30 days. " * 200).encode())
    out = handler.lambda_handler(event("ObjectCreated:Put", "policies/refund+policy.md"))["results"][0]
    assert out["status"] == "ingested" and out["chunks"] >= 3
    src = "s3://docs/policies/refund policy.md"
    assert store.docs[src]["metadata"]["title"] == "refund policy.md"

    assert handler.lambda_handler(event("ObjectCreated:Put", "policies/refund+policy.md"))["results"][0]["status"] == "unchanged"

    s3.put_object(Bucket="docs", Key="policies/refund policy.md", Body=b"Refunds now take 14 days.")
    out = handler.lambda_handler(event("ObjectCreated:Put", "policies/refund+policy.md"))["results"][0]
    assert out["status"] == "ingested" and out["chunks"] == 1

    out = handler.lambda_handler(event("ObjectRemoved:Delete", "policies/refund+policy.md"))["results"][0]
    assert out == {"source": src, "status": "deleted", "chunks": 1} and src not in store.docs


def test_unsupported_and_empty(env):
    s3, store = env
    s3.put_object(Bucket="docs", Key="a.zip", Body=b"PK")
    s3.put_object(Bucket="docs", Key="empty.txt", Body=b"   ")
    outs = [handler.lambda_handler(event("ObjectCreated:Put", k))["results"][0]["status"] for k in ("a.zip", "empty.txt")]
    assert outs == ["skipped", "empty"]
