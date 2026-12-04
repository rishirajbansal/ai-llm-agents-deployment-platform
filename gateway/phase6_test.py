"""Phase 6 acceptance test, run INSIDE a gateway task (stdlib only). scripts/verify_phase6.sh runs it.

    python3 /app/phase6_test.py

Checks that every deployment has a price (model_info) and that LiteLLM charges a cost for real calls, then makes
two small calls for each of two tenants with temporary keys, so the verify script can find their llm_cost lines
in CloudWatch and check tenant, tokens and cost. Prints the call IDs as JSON after a P6_CALLS marker.
The temporary keys are deleted at the end. A handful of short completions on the cheapest model.
"""

from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ.get("LITELLM_URL", "http://127.0.0.1:4000")
MASTER = os.environ.get("LITELLM_MASTER_KEY", "")
TENANTS = ["acme", "globex"]  # tenants/tenants.yaml; both may call "fast"
results: list[bool] = []


def check(name: str, ok: bool, detail: str = "") -> bool:
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail else ""), flush=True)
    return ok


def call(method: str, path: str, key: str, body: dict | None = None):
    req = urllib.request.Request(BASE + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, json.loads(r.read() or b"{}"), dict(r.headers)
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read().decode(errors="replace")[:300]}, dict(e.headers or {})
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        return 0, {"error": str(e)[:300]}, {}


def main() -> int:
    if not MASTER:
        print("LITELLM_MASTER_KEY is not set (run this inside a gateway task)")
        return 2

    status, info, _ = call("GET", "/model/info", MASTER)
    deployments = info.get("data", []) if status == 200 else []
    unpriced = [d.get("model_info", {}).get("id") for d in deployments
                if not (d.get("model_info", {}).get("input_cost_per_token") and d.get("model_info", {}).get("output_cost_per_token"))]
    check("every deployment has an input and output price (model_info)", status == 200 and deployments and not unpriced,
          f"{len(deployments)} deployments" + (f", no price: {unpriced}" if unpriced else ""))

    stamp = int(time.time())
    keys, calls = {}, []
    try:
        for tenant in TENANTS:
            s, data, _ = call("POST", "/key/generate", MASTER, {"team_id": tenant, "key_alias": f"{tenant}-p6test-{stamp}",
                                                                "models": ["fast"], "duration": "1h", "max_budget": 0.05})
            if not check(f"temporary key for tenant {tenant}", s == 200 and bool(data.get("key")), f"HTTP {s}"):
                continue
            keys[tenant] = data["key"]
            for i in range(2):
                s, data, headers = call("POST", "/v1/chat/completions", keys[tenant], {
                    "model": "fast", "max_tokens": 40, "temperature": 0,
                    "messages": [{"role": "user", "content": f"Phase 6 cost check {stamp}-{i}: name one colour of the rainbow."}]})
                cost = headers.get("x-litellm-response-cost")
                call_id = headers.get("x-litellm-call-id")
                usage = data.get("usage") or {}
                check(f"{tenant} call {i + 1}: answered and charged", s == 200 and cost not in (None, "", "0", "0.0"),
                      f"HTTP {s}, cost {cost}, {usage.get('prompt_tokens')} in / {usage.get('completion_tokens')} out tokens")
                calls.append({"tenant": tenant, "call_id": call_id, "cost": cost, "tokens": usage.get("total_tokens")})
    finally:
        if keys:
            call("POST", "/key/delete", MASTER, {"keys": list(keys.values())})
            print(f"INFO  deleted {len(keys)} temporary keys", flush=True)

    print("P6_CALLS " + json.dumps({"stamp": stamp, "calls": calls}), flush=True)
    failed = results.count(False)
    print(f"\n{len(results) - failed} passed, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
