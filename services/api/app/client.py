"""Tiny stdlib-only client for testing the streaming endpoint.

Run it inside the VPC (e.g. via ECS Exec into a running task), because the ALB is internal:

    python -m app.client --url http://<internal-alb-dns>/v1/chat/stream "Explain VPC endpoints in two sentences"
"""

from __future__ import annotations

import argparse
import json
import sys
import urllib.request


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("prompt")
    parser.add_argument("--url", default="http://127.0.0.1:8080/v1/chat/stream")
    parser.add_argument("--max-tokens", type=int, default=512)
    args = parser.parse_args()

    body = json.dumps({
        "messages": [{"role": "user", "content": args.prompt}],
        "max_tokens": args.max_tokens,
    }).encode()
    req = urllib.request.Request(
        args.url, data=body, method="POST",
        headers={"Content-Type": "application/json", "Accept": "text/event-stream"},
    )

    with urllib.request.urlopen(req, timeout=300) as resp:
        for raw in resp:  # reads line by line as chunks arrive
            line = raw.decode().strip()
            if not line.startswith("data: "):
                continue
            event = json.loads(line[len("data: "):])
            if event["type"] == "delta":
                print(event["text"], end="", flush=True)
            elif event["type"] == "done":
                print(f"\n\n[stop_reason={event['stop_reason']} usage={event['usage']}]")
            elif event["type"] == "error":
                print(f"\n[error] {event['message']}", file=sys.stderr)
                return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
