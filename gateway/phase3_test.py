"""Phase 3 acceptance test and benchmark, run INSIDE a gateway task (stdlib only).

    python3 /app/phase3_test.py              # checks + benchmark (3 timed runs per route)
    python3 /app/phase3_test.py --runs 5

Checks the self-hosted vLLM tier and its LiteLLM route, then sends the SAME prompt through the gateway to
fast and smart (Bedrock) and private (vLLM) and records time to first token and output tokens per second.
That is the plan's "done when". About 3 x 4 short completions; a fraction of a cent on Bedrock.
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ.get("LITELLM_URL", "http://127.0.0.1:4000")
MASTER = os.environ.get("LITELLM_MASTER_KEY", "")
VLLM = os.environ.get("VLLM_API_BASE", "").rstrip("/")          # http://<vllm-alb>/v1
VLLM_KEY = os.environ.get("VLLM_API_KEY", "")
PROMPT = "In about 120 words, explain why private VPC endpoints matter when an application sends prompts to an LLM."
results: list[tuple[str, bool]] = []


def check(name: str, ok: bool, detail: str = "") -> bool:
    results.append((name, ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail else ""), flush=True)
    return ok


def get(url: str, key: str | None, timeout: int = 15):
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {key}"} if key else {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            body = r.read().decode()
            return r.status, (json.loads(body) if body.startswith(("{", "[")) else body)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:200]
    except (urllib.error.URLError, TimeoutError) as e:
        return 0, str(getattr(e, "reason", e))


def stream(model: str, max_tokens: int = 256) -> dict:
    """One streamed completion through the gateway: deployment, TTFT, output tokens, tokens/s."""
    body = {"model": model, "max_tokens": max_tokens, "temperature": 0, "stream": True,
            "stream_options": {"include_usage": True}, "messages": [{"role": "user", "content": PROMPT}]}
    req = urllib.request.Request(BASE + "/v1/chat/completions", data=json.dumps(body).encode(), method="POST",
                                 headers={"Authorization": f"Bearer {MASTER}", "Content-Type": "application/json"})
    t0 = time.perf_counter()
    first = None
    chunks, usage, text = 0, None, []
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            deployment = r.headers.get("x-litellm-model-id", "?")
            for raw in r:
                line = raw.decode().strip()
                if not line.startswith("data: ") or line == "data: [DONE]":
                    continue
                ev = json.loads(line[6:])
                if ev.get("usage"):
                    usage = ev["usage"]
                for ch in ev.get("choices", []):
                    piece = (ch.get("delta") or {}).get("content")
                    if piece:
                        first = first or time.perf_counter()
                        chunks += 1
                        text.append(piece)
    except urllib.error.HTTPError as e:
        return {"error": f"HTTP {e.code}: {e.read().decode()[:200]}"}
    except (urllib.error.URLError, TimeoutError) as e:
        return {"error": str(getattr(e, "reason", e))}
    end = time.perf_counter()
    if first is None:
        return {"error": "no content streamed", "deployment": deployment}
    out_tokens = (usage or {}).get("completion_tokens") or chunks
    gen = max(end - first, 1e-6)
    return {"deployment": deployment, "ttft_ms": (first - t0) * 1000, "total_s": end - t0,
            "out_tokens": out_tokens, "tok_s": out_tokens / gen, "usage_exact": bool(usage),
            "thinking": "".join(text).lstrip().startswith("<think>")}


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--runs", type=int, default=3)
    args = p.parse_args()
    if not MASTER:
        print("LITELLM_MASTER_KEY not set (run inside the gateway task)")
        return 2

    # 1. The vLLM tier itself (through its internal ALB, from inside the gateway task)
    check("gateway knows the vLLM endpoint", VLLM.startswith("http") and "gpu-disabled" not in VLLM, VLLM or "VLLM_API_BASE unset")
    root = VLLM[:-3] if VLLM.endswith("/v1") else VLLM
    st, b = get(root + "/health", None)
    check("vLLM /health returns 200 (model loaded)", st == 200, f"HTTP {st} {b if st != 200 else ''}".strip())
    st, _ = get(VLLM + "/models", None)
    check("vLLM refuses requests without its API key", st == 401, f"HTTP {st}")
    st, b = get(VLLM + "/models", VLLM_KEY)
    models = b.get("data", []) if isinstance(b, dict) else []
    names = [m.get("id") for m in models]
    check("vLLM serves qwen3-8b with the API key", st == 200 and "qwen3-8b" in names,
          f"HTTP {st}, models {names}, max_model_len {models[0].get('max_model_len') if models else '?'}")

    # 2. The private route in LiteLLM
    st, b = get(BASE + "/v1/model/info", MASTER)
    routes = {m["model_name"]: m["litellm_params"]["model"] for m in (b.get("data", []) if isinstance(b, dict) else [])}
    check("LiteLLM has the private route to vLLM", routes.get("private", "").startswith("hosted_vllm/"), routes.get("private", "missing"))

    # 3. Same prompt through one gateway: Bedrock (fast, smart) vs vLLM (private)
    print(f"\nBenchmark: same prompt, max_tokens 256, temperature 0, 1 warm-up + {args.runs} timed runs per route")
    table = {}
    for model in ("fast", "smart", "private"):
        stream(model, 16)  # warm-up (connections, caches); not timed
        runs = [stream(model) for _ in range(args.runs)]
        good = [r for r in runs if "error" not in r]
        if not good:
            check(f"{model} streams through the gateway", False, runs[0].get("error", "?"))
            continue
        deps = sorted({r["deployment"] for r in good})
        table[model] = {"deployment": ", ".join(deps),
                        "ttft_ms": statistics.median(r["ttft_ms"] for r in good),
                        "tok_s": statistics.median(r["tok_s"] for r in good),
                        "out_tokens": statistics.median(r["out_tokens"] for r in good),
                        "total_s": statistics.median(r["total_s"] for r in good),
                        "exact": all(r["usage_exact"] for r in good), "thinking": any(r["thinking"] for r in good),
                        "ok": len(good)}
        check(f"{model} streams through the gateway", len(good) == args.runs, f"{len(good)}/{args.runs} runs, served by {', '.join(deps)}")
    if "private" in table:
        check("private was served by vLLM, not by its fallback", "vllm" in table["private"]["deployment"] and "fallback" not in table["private"]["deployment"],
              table["private"]["deployment"])

    print(f"\n{'route':<9}{'served by':<28}{'TTFT ms':>9}{'tokens/s':>10}{'out tok':>9}{'total s':>9}")
    for model, r in table.items():
        print(f"{model:<9}{r['deployment'][:27]:<28}{r['ttft_ms']:>9.0f}{r['tok_s']:>10.1f}{r['out_tokens']:>9.0f}{r['total_s']:>9.2f}"
              + ("" if r["exact"] else "  (tokens approx.)"))
    print("Medians. TTFT includes the gateway hop; tokens/s = output tokens / time after the first token.")
    if table.get("private", {}).get("thinking"):
        print("NOTE  Qwen3 answered with a <think> block: its reasoning tokens are counted. For short answers, disable thinking")
        print("      (chat_template_kwargs enable_thinking=false) or run vLLM with --reasoning-parser qwen3.")
    print("RESULTS_JSON " + json.dumps({k: {kk: (round(v, 2) if isinstance(v, float) else v) for kk, v in r.items()} for k, r in table.items()}))

    failed = [n for n, ok in results if not ok]
    print(f"\n{len(results) - len(failed)} passed, {len(failed)} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
