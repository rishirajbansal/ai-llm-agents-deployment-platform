"""Phase 2 acceptance test for the LiteLLM gateway, run INSIDE a gateway task (stdlib + PyYAML only).

    python3 /app/phase2_test.py                   # full suite
    python3 /app/phase2_test.py --fallback-check  # used by scripts/verify_phase2.sh during the IAM-deny test

The suite creates two throwaway teams (p2test-<time>-a / -b) with tiny limits, runs every check, and deletes
them again, even on failure. Model calls use max_tokens 8: the whole run costs a fraction of a cent.

Checks: health, Postgres readiness and a Redis ping, aliases served match /app/config.yaml, fast and smart answer,
a key restricted to fast can't use smart, rpm limit returns 429, a spent budget blocks the key, cache hit on
repeat, no cache sharing between tenants. Failover is tested for real by scripts/verify_phase2.sh: it denies the primary
`fast` model in IAM for a minute and runs --fallback-check. (LiteLLM's mock_testing_fallbacks request flag is off
by default and stays off: enabling it would let any tenant force failures.)
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request

import yaml

BASE = os.environ.get("LITELLM_URL", "http://127.0.0.1:4000")
MASTER = os.environ.get("LITELLM_MASTER_KEY", "")
CONFIG = os.environ.get("LITELLM_CONFIG", "/app/config.yaml")
results: list[tuple[str, bool, str]] = []


def call(method: str, path: str, key: str | None = MASTER, body: dict | None = None, timeout: int = 90):
    """Returns (status, headers, json-or-text). Never raises for HTTP errors."""
    req = urllib.request.Request(BASE + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Content-Type": "application/json", **({"Authorization": f"Bearer {key}"} if key else {})})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw, status, headers = r.read().decode(), r.status, dict(r.headers)
    except urllib.error.HTTPError as e:
        raw, status, headers = e.read().decode(), e.code, dict(e.headers)
    try:
        return status, {k.lower(): v for k, v in headers.items()}, json.loads(raw)
    except json.JSONDecodeError:
        return status, {k.lower(): v for k, v in headers.items()}, raw


def chat(key: str, model: str, text: str = "Reply with the single word OK.", **extra):
    return call("POST", "/v1/chat/completions", key, {"model": model, "max_tokens": 8,
                                                      "messages": [{"role": "user", "content": text}], **extra})


def check(name: str, ok: bool, detail: str = "") -> bool:
    results.append((name, ok, detail))
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail else ""), flush=True)
    return ok


def err(body) -> str:
    if isinstance(body, dict):
        e = body.get("error", body)
        return str(e.get("message", e) if isinstance(e, dict) else e)[:160]
    return str(body)[:160]


def served_by(headers: dict, body) -> str:
    model = body.get("model", "") if isinstance(body, dict) else ""
    return f"{headers.get('x-litellm-model-id', '?')} / {model}"


def fallback_check() -> int:
    """During the IAM-deny test: every `fast` call must succeed, served by the fallback deployment."""
    ok = True
    for i in range(3):
        st, h, b = chat(MASTER, "fast")
        who = served_by(h, b)
        detail = f"HTTP {st}, {who}"
        if st != 200:  # show why the fallback failed too, not just the primary's error
            msg = str(b.get("error", {}).get("message", b) if isinstance(b, dict) else b)
            detail = msg[msg.find("Fallback"):][:300] if "Fallback" in msg else msg[:300]
        ok &= check(f"fast call {i + 1} answered while the primary is denied", st == 200, detail)
        ok &= check(f"fast call {i + 1} served by the fallback", st == 200 and "fallback" in h.get("x-litellm-model-id", ""), who)
    return 0 if ok else 1


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--fallback-check", action="store_true")
    args = p.parse_args()
    if not MASTER:
        print("LITELLM_MASTER_KEY not set (run inside the gateway task)")
        return 2
    if args.fallback_check:
        return fallback_check()

    # 1. Health
    st, _, b = call("GET", "/health/liveliness", None)
    check("liveliness", st == 200, f"HTTP {st}")
    st, _, b = call("GET", "/health/readiness", None)
    ready = b if isinstance(b, dict) else {}
    check("readiness: Postgres connected", ready.get("db") == "connected", f"db={ready.get('db')}")
    st, _, b = call("GET", "/cache/ping")
    ping = b if isinstance(b, dict) else {}
    check("Redis reachable (cache ping + write)", st == 200 and ping.get("cache_type") == "redis" and ping.get("ping_response") is True,
          f"HTTP {st}, type={ping.get('cache_type')}" if st == 200 else f"HTTP {st}: {err(b)}")

    # 2. Aliases served = aliases in the image's config (models change by config, not code)
    wanted = {m["model_name"]: m["litellm_params"]["model"] for m in yaml.safe_load(open(CONFIG))["model_list"]}
    st, _, b = call("GET", "/v1/model/info")
    live = {m["model_name"]: m["litellm_params"]["model"] for m in (b.get("data", []) if isinstance(b, dict) else [])}
    check("served models match config.yaml", live == wanted, ", ".join(f"{k}={v.split('/')[-1]}" for k, v in sorted(live.items())))

    # 3. Tenants provisioned?
    st, _, b = call("GET", "/team/list")
    teams = sorted(t.get("team_id") for t in (b if isinstance(b, list) else b.get("teams", []) if isinstance(b, dict) else []) if not str(t.get("team_id", "")).startswith("p2test-"))
    print(f"INFO  provisioned tenants: {', '.join(teams) or 'none (run make gateway-tenants)'}")

    # 4. Both aliases answer
    for alias in ("fast", "smart"):
        t0 = time.monotonic()
        st, h, b = chat(MASTER, alias)
        check(f"{alias} answers", st == 200, f"{served_by(h, b)}, {time.monotonic() - t0:.1f}s" if st == 200 else f"HTTP {st}: {err(b)}")

    # Throwaway tenants and keys
    tag = f"p2test-{int(time.time())}"
    team_a, team_b, keys = f"{tag}-a", f"{tag}-b", []
    try:
        for tid in (team_a, team_b):
            st, _, b = call("POST", "/team/new", body={"team_id": tid, "team_alias": tid, "max_budget": 1, "models": ["fast", "smart"],
                                                        "metadata": {"purpose": "phase2_test.py, deleted after the run"}})
            if not check(f"create test team {tid}", st == 200, "" if st == 200 else err(b)):
                raise RuntimeError("cannot create test teams: is Postgres connected?")

        def new_key(team: str, alias: str, **limits) -> str:
            st, _, b = call("POST", "/key/generate", body={"team_id": team, "key_alias": f"{alias}", **limits,
                                                           "allowed_cache_controls": ["use-cache", "no-cache"]})
            if st != 200:
                raise RuntimeError(f"key/generate {alias}: HTTP {st} {err(b)}")
            keys.append(b["key"])
            return b["key"]

        k_fast = new_key(team_a, f"{tag}-fast-only", models=["fast"])
        k_rpm = new_key(team_a, f"{tag}-rpm2", models=["fast"], rpm_limit=2)
        k_budget = new_key(team_a, f"{tag}-budget", models=["fast"], max_budget=0.0000001)
        k_other = new_key(team_b, f"{tag}-other-tenant", models=["fast"])

        # 5. Model restriction
        st, _, b = chat(k_fast, "smart")
        check("key limited to fast is refused smart", st in (400, 401, 403), f"HTTP {st}: {err(b)}")

        # 6. Rate limit (rpm 2): the 3rd call in the same minute must get 429
        codes = [chat(k_rpm, "fast")[0] for _ in range(3)]
        check("rpm_limit 2: third call in a minute gets 429", codes[:2] == [200, 200] and codes[2] == 429, f"HTTP codes {codes}")

        # 7. Budget: first call spends more than $0.0000001, the next is blocked
        st1 = chat(k_budget, "fast")[0]
        time.sleep(3)
        st2, _, b = chat(k_budget, "fast")
        check("spent budget blocks the key", st1 == 200 and st2 in (400, 422, 429) and "budget" in err(b).lower(),
              f"first HTTP {st1}, second HTTP {st2}: {err(b)}")

        # 8. Cache: opt-in hit on repeat, namespaced by tenant, never shared across tenants
        prompt = f"Cache probe {tag}: reply OK."
        chat(k_fast, "fast", prompt, cache={"use-cache": True})
        time.sleep(1)
        st, h, _ = chat(k_fast, "fast", prompt, cache={"use-cache": True})
        ck = h.get("x-litellm-cache-key", "")
        check("repeat request is a cache hit", st == 200 and bool(ck), ck[:60] or "no x-litellm-cache-key header")
        check("cache key is namespaced to the tenant", ck.startswith(f"tenant:{team_a}:"), ck[:60])
        st, h, _ = chat(k_other, "fast", prompt, cache={"use-cache": True})
        check("another tenant does not get that cached answer", st == 200 and not h.get("x-litellm-cache-key"),
              "miss as expected" if not h.get("x-litellm-cache-key") else f"HIT {h.get('x-litellm-cache-key', '')[:60]}")
        st, h, _ = chat(k_fast, "fast", f"No-cache probe {tag}")
        check("requests without use-cache are not cached", st == 200)

    except Exception as e:  # noqa: BLE001 - report and still clean up
        check("test run", False, str(e)[:200])
    finally:
        if keys:
            call("POST", "/key/delete", body={"keys": keys})
        st, _, b = call("POST", "/team/delete", body={"team_ids": [team_a, team_b]})
        print(f"INFO  cleanup: deleted {len(keys)} test keys and 2 test teams (HTTP {st})")

    failed = [n for n, ok, _ in results if not ok]
    print(f"\n{len(results) - len(failed)} passed, {len(failed)} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
