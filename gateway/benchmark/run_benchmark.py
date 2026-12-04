"""Phase 6 cost benchmark, run INSIDE a gateway task (stdlib only). `make cost-benchmark` runs it.

    python3 /app/benchmark/run_benchmark.py                         # small, large, vllm; 1 pass + throughput
    python3 /app/benchmark/run_benchmark.py --reps 2 --concurrency 1,4,8,16
    python3 /app/benchmark/run_benchmark.py --models small=fast,large=smart-fallback

For each model it sends the same questions (questions.json) through the gateway, so every call is billed,
guardrailed and logged like production traffic, and records per request: input and output tokens, latency,
the cost LiteLLM charged (x-litellm-response-cost), the characters the guardrail checks, and a rough quality
signal (expected words found). A second pass at increasing concurrency measures throughput: what one vLLM
instance can serve decides how many GPUs a volume needs; for Bedrock it shows latency under parallel load.

Fallbacks are disabled, so 'vllm' really is the GPU tier (when it is scaled to zero it is reported as
unavailable instead of being silently answered by Bedrock). Calls use a temporary key 'cost-benchmark'
(no team), deleted at the end. The result is printed as JSON between BENCHMARK_JSON_BEGIN/END markers;
evals/benchmark/cost_model.py turns it into monthly costs at 10k / 100k / 1M requests.
"""

from __future__ import annotations

import argparse
import concurrent.futures as cf
import json
import os
import statistics
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

BASE = os.environ.get("LITELLM_URL", "http://127.0.0.1:4000")
MASTER = os.environ.get("LITELLM_MASTER_KEY", "")
QUESTIONS = Path(__file__).with_name("questions.json")
DEFAULT_MODELS = "small=fast,large=smart-fallback,vllm=private"
SYSTEM = "You are a concise support assistant for Acme Networks. Answer accurately and briefly."


def http(method: str, path: str, key: str, body: dict | None = None, timeout: int = 300):
    req = urllib.request.Request(BASE + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
    t0 = time.perf_counter()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"{}"), dict(r.headers), time.perf_counter() - t0
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read().decode(errors="replace")[:300]}, dict(e.headers or {}), time.perf_counter() - t0
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        return 0, {"error": str(getattr(e, "reason", e))[:300]}, {}, time.perf_counter() - t0


def pct(values: list[float], p: float) -> float | None:
    if not values:
        return None
    v = sorted(values)
    return round(v[min(len(v) - 1, int(round(p / 100 * (len(v) - 1))))], 3)


def mean(values) -> float | None:
    values = [x for x in values if x is not None]
    return round(statistics.fmean(values), 6) if values else None


def ask(key: str, alias: str, q: dict, max_tokens: int) -> dict:
    body = {"model": alias, "temperature": 0, "max_tokens": max_tokens, "disable_fallbacks": True,
            "metadata": {"tags": ["cost-benchmark"]},
            "messages": [{"role": "system", "content": SYSTEM}, {"role": "user", "content": q["prompt"]}]}
    status, data, headers, seconds = http("POST", "/v1/chat/completions", key, body)
    row = {"id": q["id"], "size": q["size"], "status": status, "seconds": round(seconds, 3),
           "user_chars": len(q["prompt"]), "deployment": headers.get("x-litellm-model-id")}
    if status != 200:
        row["error"] = data.get("error")
        return row
    usage = data.get("usage") or {}
    answer = ((data.get("choices") or [{}])[0].get("message") or {}).get("content") or ""
    cost = headers.get("x-litellm-response-cost")
    found = [w for w in q.get("expect", []) if w.lower() in answer.lower()]
    row.update(prompt_tokens=usage.get("prompt_tokens"), completion_tokens=usage.get("completion_tokens"),
               answer_chars=len(answer), cost_usd=float(cost) if cost not in (None, "", "None") else None,
               quality=round(len(found) / len(q["expect"]), 2) if q.get("expect") else None)
    return row


def summarise(rows: list[dict]) -> dict:
    ok = [r for r in rows if r["status"] == 200]
    by_size = {}
    for size in sorted({r["size"] for r in rows}):
        sub = [r for r in ok if r["size"] == size]
        by_size[size] = {"n": len(sub), "prompt_tokens": mean(r["prompt_tokens"] for r in sub),
                         "completion_tokens": mean(r["completion_tokens"] for r in sub)}
    lat = [r["seconds"] for r in ok]
    return {
        "requests": len(rows), "ok": len(ok), "errors": len(rows) - len(ok),
        "error_samples": list({str(r.get("error"))[:160] for r in rows if r["status"] != 200})[:3],
        "deployments": sorted({r["deployment"] for r in ok if r.get("deployment")}),
        "prompt_tokens": mean(r["prompt_tokens"] for r in ok), "completion_tokens": mean(r["completion_tokens"] for r in ok),
        "user_chars": mean(r["user_chars"] for r in ok), "answer_chars": mean(r["answer_chars"] for r in ok),
        "cost_usd": mean(r["cost_usd"] for r in ok), "quality": mean(r["quality"] for r in ok),
        "latency_p50_s": pct(lat, 50), "latency_p95_s": pct(lat, 95), "by_size": by_size,
    }


def throughput(key: str, alias: str, questions: list[dict], level: int, per_worker: int, max_tokens: int) -> dict:
    jobs = [questions[i % len(questions)] for i in range(level * per_worker)]
    t0 = time.perf_counter()
    with cf.ThreadPoolExecutor(max_workers=level) as pool:
        rows = list(pool.map(lambda q: ask(key, alias, q, max_tokens), jobs))
    wall = time.perf_counter() - t0
    ok = [r for r in rows if r["status"] == 200]
    out_tokens = sum(r.get("completion_tokens") or 0 for r in ok)
    lat = [r["seconds"] for r in ok]
    return {"concurrency": level, "requests": len(rows), "ok": len(ok), "wall_s": round(wall, 2),
            "requests_per_s": round(len(ok) / wall, 3) if wall else None,
            "output_tokens_per_s": round(out_tokens / wall, 1) if wall else None,
            "latency_p50_s": pct(lat, 50), "latency_p95_s": pct(lat, 95),
            "throttled": sum(1 for r in rows if r["status"] == 429)}


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--models", default=DEFAULT_MODELS, help="label=alias,... (default %(default)s)")
    ap.add_argument("--reps", type=int, default=1, help="passes over the question set (default 1)")
    ap.add_argument("--max-tokens", type=int, default=400)
    ap.add_argument("--concurrency", default="1,4,8", help="throughput levels; empty to skip (default 1,4,8)")
    ap.add_argument("--per-worker", type=int, default=3, help="requests per worker at each level (default 3)")
    args = ap.parse_args()
    if not MASTER:
        print("LITELLM_MASTER_KEY is not set (run this inside a gateway task)")
        return 2

    questions = json.loads(QUESTIONS.read_text())["questions"]
    models = dict(item.split("=", 1) for item in args.models.split(",") if "=" in item)
    levels = [int(x) for x in args.concurrency.split(",") if x.strip()]

    status, data, _, _ = http("POST", "/key/generate", MASTER, {"key_alias": f"cost-benchmark-{int(time.time())}",
                                                               "duration": "2h", "metadata": {"purpose": "cost-benchmark"}})
    if status != 200 or not data.get("key"):
        print(f"could not create the benchmark key: HTTP {status} {data}")
        return 2
    key = data["key"]
    result = {"started": datetime.now(timezone.utc).isoformat(timespec="seconds"), "max_tokens": args.max_tokens,
              "reps": args.reps, "questions": len(questions), "system_prompt_chars": len(SYSTEM), "models": {}}
    try:
        for label, alias in models.items():
            print(f"== {label} ({alias})", flush=True)
            probe = ask(key, alias, questions[0], 16)
            if probe["status"] != 200:
                print(f"   unavailable: HTTP {probe['status']} {str(probe.get('error'))[:160]}", flush=True)
                result["models"][label] = {"alias": alias, "available": False, "error": probe.get("error"), "status": probe["status"]}
                continue
            rows = [ask(key, alias, q, args.max_tokens) for _ in range(args.reps) for q in questions]
            summary = summarise(rows)
            print(f"   {summary['ok']}/{summary['requests']} ok, {summary['prompt_tokens']} in / {summary['completion_tokens']} out tokens, "
                  f"p50 {summary['latency_p50_s']} s, ${summary['cost_usd']} per request, quality {summary['quality']}", flush=True)
            tp = []
            for level in levels:
                t = throughput(key, alias, questions, level, args.per_worker, args.max_tokens)
                print(f"   concurrency {level}: {t['requests_per_s']} req/s, {t['output_tokens_per_s']} out tok/s, "
                      f"p95 {t['latency_p95_s']} s, {t['throttled']} throttled", flush=True)
                tp.append(t)
            result["models"][label] = {"alias": alias, "available": True, **summary, "throughput": tp, "rows": rows}
    finally:
        http("POST", "/key/delete", MASTER, {"keys": [key]})
    result["finished"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
    print("BENCHMARK_JSON_BEGIN")
    print(json.dumps(result, indent=1))  # many short lines: safe through ECS Exec
    print("BENCHMARK_JSON_END", flush=True)
    return 0 if any(m.get("available") for m in result["models"].values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
