"""Copy a model folder from S3 to a local directory, then exit 0 so the vLLM container can start.

Runs as the init container of the gpu-inference task. The destination is a host folder that survives task
restarts on the same instance, so a redeploy only re-checks the files (ETag + size) instead of downloading
~16 GB again. A manifest is written last; a partial copy never looks complete.

Env: SOURCE_URI (s3://bucket/prefix/), DEST_DIR (/models), MAX_CONCURRENCY (default 16).
"""

from __future__ import annotations

import json
import logging
import os
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from urllib.parse import urlparse

import boto3
from boto3.s3.transfer import TransferConfig

MANIFEST = ".weights-manifest.json"
REQUIRED = ("config.json",)
log = logging.getLogger("weights-sync")


def parse_s3_uri(uri: str) -> tuple[str, str]:
    parsed = urlparse(uri)
    if parsed.scheme != "s3" or not parsed.netloc:
        raise ValueError(f"SOURCE_URI must look like s3://bucket/prefix/, got {uri!r}")
    prefix = parsed.path.lstrip("/")
    return parsed.netloc, (prefix.rstrip("/") + "/") if prefix else ""


def list_objects(s3, bucket: str, prefix: str) -> dict[str, dict]:
    objects = {}
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
        for obj in page.get("Contents", []):
            rel = obj["Key"][len(prefix):]
            if rel and not rel.endswith("/"):
                objects[rel] = {"etag": obj["ETag"].strip('"'), "size": obj["Size"]}
    return objects


def load_manifest(dest: Path) -> dict:
    try:
        return json.loads((dest / MANIFEST).read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return {}


def sync(s3, source_uri: str, dest_dir: str, max_concurrency: int = 16) -> dict:
    bucket, prefix = parse_s3_uri(source_uri)
    dest = Path(dest_dir)
    dest.mkdir(parents=True, exist_ok=True)

    remote = list_objects(s3, bucket, prefix)
    if not remote:
        raise RuntimeError(f"no objects under {source_uri}: upload the weights first (scripts/upload_model_weights.sh)")
    missing = [f for f in REQUIRED if f not in remote]
    if missing:
        raise RuntimeError(f"{source_uri} is not a Hugging Face model folder: missing {missing}")

    old = load_manifest(dest).get("files", {})
    todo = [rel for rel, meta in remote.items()
            if old.get(rel) != meta or not (dest / rel).is_file() or (dest / rel).stat().st_size != meta["size"]]

    (dest / MANIFEST).unlink(missing_ok=True)  # incomplete until rewritten below
    config = TransferConfig(multipart_chunksize=64 * 1024 * 1024, max_concurrency=8)
    total = sum(remote[r]["size"] for r in todo)
    log.info("%d files, %d to download (%.1f GB)", len(remote), len(todo), total / 1e9)

    started = time.monotonic()

    def fetch(rel: str) -> str:
        target = dest / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_name(target.name + ".partial")
        s3.download_file(bucket, prefix + rel, str(tmp), Config=config)
        tmp.replace(target)
        return rel

    with ThreadPoolExecutor(max_workers=max_concurrency) as pool:
        for fut in as_completed([pool.submit(fetch, rel) for rel in todo]):
            log.info("downloaded %s", fut.result())

    for stale in set(old) - set(remote):  # files removed from S3
        (dest / stale).unlink(missing_ok=True)

    (dest / MANIFEST).write_text(json.dumps({"source": source_uri, "files": remote}, indent=1))
    took = time.monotonic() - started
    log.info("done in %.0fs (%.0f MB/s)", took, total / 1e6 / took if took else 0)
    return {"files": len(remote), "downloaded": len(todo), "bytes": total}


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    try:
        sync(boto3.client("s3"), os.environ["SOURCE_URI"], os.environ.get("DEST_DIR", "/models"),
             int(os.environ.get("MAX_CONCURRENCY", "16")))
    except Exception as err:  # non-zero exit keeps vLLM from starting on a partial model
        log.error("weights sync failed: %s", err)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
