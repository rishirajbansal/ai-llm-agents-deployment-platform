"""Smoke test for the LiteLLM gateway (stdlib only, baked into the image).

Runs inside the VPC because the ALB is internal. Easiest: ECS Exec into a gateway task (`make gateway-smoke`):

    python3 /app/smoke_test.py                       # against the local proxy on :4000
    python3 /app/smoke_test.py --url http://<internal-alb-dns>

Checks: /health/liveliness, /v1/models lists the aliases, `fast` and `smart` answer, and `fast` streams.
Reads the key from LITELLM_MASTER_KEY (already set in the gateway task) unless --key is given.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request


def call(url: str, key: str | None, body: dict | None = None, timeout: int = 120):
    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = f"Bearer {key}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data else "GET")
    return urllib.request.urlopen(req, timeout=timeout)


def chat(base: str, key: str, model: str) -> bool:
    body = {"model": model, "max_tokens": 64,
            "messages": [{"role": "user", "content": "Reply with one short sentence about VPC endpoints."}]}
    start = time.perf_counter()
    with call(f"{base}/v1/chat/completions", key, body) as resp:
        payload = json.load(resp)
        headers = {k: v for k, v in resp.headers.items() if k.lower().startswith("x-litellm")}
    took = time.perf_counter() - start
    text = payload["choices"][0]["message"]["content"].strip()
    usage = payload.get("usage", {})
    print(f"[ok] {model:<6} -> {payload.get('model')}  {took:.2f}s  "
          f"tokens in/out {usage.get('prompt_tokens')}/{usage.get('completion_tokens')}")
    print(f"     {text[:120]}")
    if headers.get("x-litellm-model-id"):
        print(f"     deployment: {headers['x-litellm-model-id']}  (a *-fallback-* id means the fallback served it)")
    return bool(text)


def stream(base: str, key: str, model: str) -> bool:
    body = {"model": model, "max_tokens": 64, "stream": True,
            "messages": [{"role": "user", "content": "Count from 1 to 5."}]}
    start = time.perf_counter()
    first = None
    chunks = 0
    with call(f"{base}/v1/chat/completions", key, body) as resp:
        for raw in resp:
            line = raw.decode().strip()
            if not line.startswith("data: ") or line == "data: [DONE]":
                continue
            delta = json.loads(line[6:])["choices"][0].get("delta", {}).get("content")
            if delta:
                first = first or time.perf_counter() - start
                chunks += 1
    print(f"[ok] {model:<6} stream: {chunks} chunks, time to first token {first or 0:.2f}s")
    return chunks > 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://127.0.0.1:4000")
    parser.add_argument("--key", default=os.environ.get("LITELLM_MASTER_KEY"))
    args = parser.parse_args()
    base = args.url.rstrip("/")
    if not args.key:
        print("No key: set LITELLM_MASTER_KEY or pass --key", file=sys.stderr)
        return 2

    try:
        with call(f"{base}/health/liveliness", None, timeout=10) as resp:
            print(f"[ok] liveliness {resp.status}")
        with call(f"{base}/v1/models", args.key, timeout=10) as resp:
            names = {m["id"] for m in json.load(resp)["data"]}
        missing = {"fast", "smart"} - names
        print(f"[{'ok' if not missing else 'FAIL'}] models: {sorted(names)}")
        ok = not missing
        ok &= chat(base, args.key, "fast")
        ok &= chat(base, args.key, "smart")
        ok &= stream(base, args.key, "fast")
    except urllib.error.HTTPError as err:
        print(f"[FAIL] HTTP {err.code}: {err.read().decode()[:500]}", file=sys.stderr)
        return 1
    except urllib.error.URLError as err:
        print(f"[FAIL] {err.reason}", file=sys.stderr)
        return 1

    print("PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
