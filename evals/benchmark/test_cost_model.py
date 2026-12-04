"""cost_model.py on a synthetic benchmark result (no AWS)."""

import json
import math
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import cost_model  # noqa: E402

PRICING = json.loads((HERE / "pricing.json").read_text())


def rows(n, prompt, completion, user_chars, answer_chars, cost=None):
    return [{"status": 200, "prompt_tokens": prompt, "completion_tokens": completion, "user_chars": user_chars,
             "answer_chars": answer_chars, "cost_usd": cost, "size": "short"} for _ in range(n)]


def results(vllm_available=True):
    return {"started": "t0", "finished": "t1", "questions": 4, "reps": 1, "max_tokens": 400, "models": {
        "small": {"alias": "fast", "available": True, "latency_p50_s": 0.8, "latency_p95_s": 1.5, "quality": 0.9,
                  "rows": rows(4, 300, 150, 1200, 700, cost=0.000024)},
        "large": {"alias": "smart-fallback", "available": True, "latency_p50_s": 2.0, "latency_p95_s": 4.0, "quality": 0.95,
                  "rows": rows(4, 300, 200, 1200, 900)},
        "vllm": {"alias": "private", "available": vllm_available, "latency_p50_s": 3.0, "latency_p95_s": 5.0, "quality": 0.85,
                 "rows": rows(4, 320, 180, 1200, 800) if vllm_available else [],
                 "throughput": [
                     {"concurrency": 1, "requests": 3, "ok": 3, "requests_per_s": 0.3, "latency_p95_s": 3.5},
                     {"concurrency": 8, "requests": 24, "ok": 24, "requests_per_s": 1.0, "latency_p95_s": 8.0},
                     {"concurrency": 16, "requests": 48, "ok": 48, "requests_per_s": 1.4, "latency_p95_s": 14.0},
                 ] if vllm_available else []},
    }}


def build(**kw):
    return cost_model.build(results(kw.pop("vllm_available", True)), PRICING, [10_000, 100_000, 1_000_000], **kw)


def total(model, option, volume):
    return next(r for r in model["table"] if r["option"] == option and r["volume"] == volume)


def test_guardrail_units_count_both_checks():
    req = cost_model.per_request(results()["models"]["small"], 1000)
    assert req["guardrail_units"] == 3  # 1,200 chars in = 2 units, 700 chars out = 1 unit


def test_bedrock_cost_is_linear_in_volume():
    m = build()
    small_10k, small_1m = total(m, "small", 10_000), total(m, "small", 1_000_000)
    assert math.isclose(small_1m["total_usd"], 100 * small_10k["total_usd"], rel_tol=1e-3)
    # 300 x $0.04 + 150 x $0.08 per 1M tokens per request, plus 3 units x $0.0004
    assert math.isclose(small_10k["model_usd"], 10_000 * (300 * 0.04 + 150 * 0.08) / 1e6, rel_tol=1e-3)
    assert math.isclose(small_10k["guardrail_usd"], 10_000 * 3 * 0.0004, rel_tol=1e-3)


def test_vllm_capacity_uses_highest_concurrency_within_slo():
    cap, note = cost_model.vllm_capacity(results()["models"]["vllm"], slo_s=10, utilization=0.6)
    assert math.isclose(cap, 0.6) and "concurrency 8" in note  # 16 breaks the 10 s p95 SLO


def test_vllm_has_a_floor_of_one_gpu_and_scales_in_whole_gpus():
    m = build()
    low, high = total(m, "vllm", 10_000), total(m, "vllm", 1_000_000)
    assert low["gpu_instances"] == 1
    assert math.isclose(low["gpu_usd"], 250 * (0.8048 + 0.022), rel_tol=1e-3)
    # 1M / (250 h x 3600) x 3 peak = 3.33 req/s at 0.6 req/s per GPU -> 6 GPUs
    assert high["gpu_instances"] == 6


def test_break_even_and_chargeback_are_reported():
    m = build()
    be = {(b["vllm"], b["bedrock"]): b["volume"] for b in m["break_even"]}
    assert set(be) == {("vllm", "small"), ("vllm", "large")}
    assert be[("vllm", "large")] is None or be[("vllm", "large")] > 10_000
    rates = [c["usd_per_million_tokens"] for c in m["chargeback"]]
    assert rates[0] > rates[-1] > 0  # fixed GPU cost spread over more tokens


def test_vllm_off_is_skipped_unless_capacity_is_given():
    m = build(vllm_available=False)
    assert {r["option"] for r in m["table"]} == {"small", "large"} and any("unavailable" in n for n in m["notes"])
    m = build(vllm_available=False, capacity_override=0.5)
    assert total(m, "vllm", 10_000)["gpu_instances"] == 1


def test_spot_is_cheaper():
    assert total(build(spot=True), "vllm", 10_000)["gpu_usd"] < total(build(), "vllm", 10_000)["gpu_usd"]


def test_report_files(tmp_path):
    path = tmp_path / "benchmark-x.json"
    path.write_text(json.dumps(results()))
    assert cost_model.main([str(path)]) == 0
    md = path.with_suffix(".md").read_text()
    assert "## Monthly cost" in md and "1M" in md and "cheapest" in md and "## Break-even" in md
    assert path.with_suffix(".csv").read_text().startswith("option,")
