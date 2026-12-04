"""sync_weights.py against an in-memory S3 (moto)."""

import json

import boto3
import pytest
from moto import mock_aws

import sync_weights as sw

BUCKET = "weights"
URI = f"s3://{BUCKET}/models/qwen3-8b/"


@pytest.fixture()
def s3():
    with mock_aws():
        client = boto3.client("s3", region_name="us-east-1")
        client.create_bucket(Bucket=BUCKET)
        for key, body in {
            "config.json": b"{}",
            "model-00001-of-00002.safetensors": b"a" * 1000,
            "model-00002-of-00002.safetensors": b"b" * 500,
            "tokenizer/tokenizer.json": b"{}",
        }.items():
            client.put_object(Bucket=BUCKET, Key=f"models/qwen3-8b/{key}", Body=body)
        client.put_object(Bucket=BUCKET, Key="models/other/config.json", Body=b"{}")
        yield client


def test_first_sync_downloads_everything_and_writes_manifest(s3, tmp_path):
    out = sw.sync(s3, URI, str(tmp_path))
    assert out == {"files": 4, "downloaded": 4, "bytes": 1504}
    assert (tmp_path / "tokenizer" / "tokenizer.json").read_bytes() == b"{}"
    assert not (tmp_path / "other").exists(), "only the given prefix"
    manifest = json.loads((tmp_path / sw.MANIFEST).read_text())
    assert set(manifest["files"]) == {"config.json", "model-00001-of-00002.safetensors",
                                      "model-00002-of-00002.safetensors", "tokenizer/tokenizer.json"}
    assert not list(tmp_path.rglob("*.partial"))


def test_second_sync_downloads_nothing(s3, tmp_path):
    sw.sync(s3, URI, str(tmp_path))
    assert sw.sync(s3, URI, str(tmp_path))["downloaded"] == 0


def test_changed_truncated_and_removed_files(s3, tmp_path):
    sw.sync(s3, URI, str(tmp_path))
    s3.put_object(Bucket=BUCKET, Key="models/qwen3-8b/config.json", Body=b'{"v": 2}')    # changed in S3
    (tmp_path / "model-00002-of-00002.safetensors").write_bytes(b"b" * 10)              # truncated locally
    s3.delete_object(Bucket=BUCKET, Key="models/qwen3-8b/tokenizer/tokenizer.json")     # removed from S3
    out = sw.sync(s3, URI, str(tmp_path))
    assert out["downloaded"] == 2
    assert (tmp_path / "config.json").read_bytes() == b'{"v": 2}'
    assert (tmp_path / "model-00002-of-00002.safetensors").stat().st_size == 500
    assert not (tmp_path / "tokenizer" / "tokenizer.json").exists()


def test_empty_prefix_and_non_model_folder_fail(s3, tmp_path):
    with pytest.raises(RuntimeError, match="no objects"):
        sw.sync(s3, f"s3://{BUCKET}/models/missing/", str(tmp_path))
    s3.put_object(Bucket=BUCKET, Key="models/bad/readme.md", Body=b"x")
    with pytest.raises(RuntimeError, match="missing"):
        sw.sync(s3, f"s3://{BUCKET}/models/bad/", str(tmp_path))


def test_failure_leaves_no_manifest(s3, tmp_path, monkeypatch):
    sw.sync(s3, URI, str(tmp_path))
    s3.put_object(Bucket=BUCKET, Key="models/qwen3-8b/config.json", Body=b'{"v": 3}')
    monkeypatch.setattr(s3, "download_file", lambda *a, **k: (_ for _ in ()).throw(OSError("network")))
    with pytest.raises(OSError):
        sw.sync(s3, URI, str(tmp_path))
    assert not (tmp_path / sw.MANIFEST).exists(), "vLLM must not start on a half-updated model"


@pytest.mark.parametrize("uri", ["models/x", "https://bucket/x", "s3:///x"])
def test_bad_uri(uri):
    with pytest.raises(ValueError):
        sw.parse_s3_uri(uri)


def test_main_exit_codes(s3, tmp_path, monkeypatch):
    monkeypatch.setattr(sw.boto3, "client", lambda *_a, **_k: s3)
    monkeypatch.setenv("SOURCE_URI", URI)
    monkeypatch.setenv("DEST_DIR", str(tmp_path))
    assert sw.main() == 0
    monkeypatch.setenv("SOURCE_URI", f"s3://{BUCKET}/nope/")
    assert sw.main() == 1
