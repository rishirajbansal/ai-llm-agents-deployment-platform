"""Turn a gateway benchmark (gateway/benchmark/run_benchmark.py) into monthly costs at several volumes.

    python3 evals/benchmark/cost_model.py reports/benchmark-20261203-190000.json
    python3 evals/benchmark/cost_model.py RESULTS.json --volumes 10000,100000,1000000 --active-hours 730
    python3 evals/benchmark/cost_model.py RESULTS.json --vllm-capacity-rps 1.5     # vLLM was off during the run

Bedrock (small and large model): measured tokens per request x list price per token, so cost grows linearly.
vLLM: GPU instances sized for the peak hour from the measured requests/s one instance sustains within the
latency SLO, running all active hours, plus the tier's always-on parts; cost is flat until the next GPU.
Every option also pays the Bedrock guardrail (two checks per call), which the gateway applies to all routes.

Writes <results>.md (report) and <results>.csv next to the results file. Standard library only.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
from pathlib import Path

HERE = Path(__file__).resolve().parent


def text_units(chars: int, unit: int = 1000) -> int:
    return max(1, math.ceil(chars / unit)) if chars and chars > 0 else 0


def per_request(model: dict, unit_chars: int) -> dict:
    rows = [r for r in model.get("rows", []) if r.get("status") == 200]
    n = len(rows) or 1
    return {
        "prompt_tokens": sum(r.get("prompt_tokens") or 0 for r in rows) / n,
        "completion_tokens": sum(r.get("completion_tokens") or 0 for r in rows) / n,
        "guardrail_units": sum(text_units(r.get("user_chars", 0), unit_chars) + text_units(r.get("answer_chars", 0), unit_chars)
                               for r in rows) / n,
        "charged_usd": (sum(r["cost_usd"] for r in rows if r.get("cost_usd") is not None) / n) if rows else None,
        "latency_p50_s": model.get("latency_p50_s"), "latency_p95_s": model.get("latency_p95_s"),
        "quality": model.get("quality"), "n": len(rows),
    }


def vllm_capacity(model: dict, slo_s: float, utilization: float) -> tuple[float | None, str]:
    """Requests/s one instance sustains: highest measured concurrency that meets the p95 SLO without errors."""
    levels = [t for t in model.get("throughput", []) if t.get("requests_per_s")]
    good = [t for t in levels if t["ok"] == t["requests"] and (t.get("latency_p95_s") or 1e9) <= slo_s]
    pick = max(good, key=lambda t: t["requests_per_s"]) if good else (min(levels, key=lambda t: t["concurrency"]) if levels else None)
    if not pick:
        return None, "not measured"
    note = f"{pick['requests_per_s']} req/s measured at concurrency {pick['concurrency']} (p95 {pick['latency_p95_s']} s)"
    if not good:
        note += f", no level met the {slo_s} s p95 SLO"
    return pick["requests_per_s"] * utilization, note + f", x{utilization} utilization target"


def bedrock_month(volume: int, req: dict, price: dict, guardrail_rate: float) -> dict:
    tokens = volume * (req["prompt_tokens"] * price["input"] + req["completion_tokens"] * price["output"]) / 1e6
    guard = volume * req["guardrail_units"] * guardrail_rate
    return {"model_usd": tokens, "gpu_instances": 0, "gpu_usd": 0.0, "fixed_usd": 0.0, "guardrail_usd": guard, "total_usd": tokens + guard}


def vllm_month(volume: int, req: dict, cap_rps: float, v: dict, t: dict, guardrail_rate: float, spot: bool = False) -> dict:
    hours = t["active_hours_per_month"]
    peak_rps = volume / (hours * 3600) * t["peak_to_average"]
    instances = max(v["min_instances"], math.ceil(peak_rps / cap_rps)) if cap_rps else v["min_instances"]
    hourly = (v["spot_hourly"] if spot else v["hourly"]) + v["ebs_hourly"]
    gpu = instances * hours * hourly
    guard = volume * req["guardrail_units"] * guardrail_rate
    return {"model_usd": 0.0, "gpu_instances": instances, "gpu_usd": gpu, "fixed_usd": v["fixed_monthly"],
            "guardrail_usd": guard, "total_usd": gpu + v["fixed_monthly"] + guard, "peak_rps": peak_rps}


def break_even(cost_a, cost_b, lo: int = 1_000, hi: int = 100_000_000) -> int | None:
    """Smallest volume (log-scanned) from which option A costs no more than option B."""
    v = lo
    while v <= hi:
        if cost_a(v) <= cost_b(v):
            return v
        v = int(v * 1.1) + 1
    return None


def fmt_usd(x: float) -> str:
    return f"${x:,.2f}" if x >= 1 else f"${x:.4f}" if x >= 0.01 else f"${x:.6f}"


def fmt_n(n) -> str:
    return "-" if n is None else (f"{n/1e6:g}M" if n >= 1e6 else f"{n/1e3:g}k" if n >= 1e3 else str(n))


def build(results: dict, pricing: dict, volumes: list[int], active_hours: float | None = None,
          capacity_override: float | None = None, spot: bool = False) -> dict:
    t = dict(pricing["traffic"])
    if active_hours:
        t["active_hours_per_month"] = active_hours
    v, g = pricing["vllm"], pricing["guardrail"]
    rate, unit = g["per_text_unit"], g["text_unit_chars"]
    options, notes = [], []
    for label, m in results["models"].items():
        if not m.get("available"):
            if label == "vllm" and capacity_override:
                pass
            else:
                notes.append(f"{label} ({m.get('alias')}) was unavailable during the run (HTTP {m.get('status')}): not costed.")
                continue
        alias = m.get("alias")
        if alias in pricing["bedrock_per_million_tokens"]:
            req = per_request(m, unit)
            price = pricing["bedrock_per_million_tokens"][alias]
            options.append({"label": label, "alias": alias, "kind": "bedrock", "model": price["model"], "req": req,
                            "cost": (lambda vol, req=req, price=price: bedrock_month(vol, req, price, rate)),
                            "basis": f"${price['input']} in / ${price['output']} out per 1M tokens"})
        else:
            req = per_request(m, unit) if m.get("available") else None
            if req is None:  # vLLM off: borrow token/guardrail profile from the small model
                donor = next((o for o in options if o["kind"] == "bedrock"), None)
                req = dict(donor["req"]) if donor else {"prompt_tokens": 0, "completion_tokens": 0, "guardrail_units": 2}
                req.update(latency_p50_s=None, latency_p95_s=None, quality=None, n=0, charged_usd=None)
            cap, cap_note = (capacity_override, f"{capacity_override} req/s given on the command line") if capacity_override \
                else vllm_capacity(m, v["latency_slo_p95_s"], v["utilization_target"])
            if not cap:
                notes.append(f"{label}: no throughput measured, so GPU capacity is unknown: not costed (use --vllm-capacity-rps).")
                continue
            options.append({"label": label, "alias": alias, "kind": "vllm", "model": f"Qwen3 8B on {v['instance_type']}" + (" (spot)" if spot else ""),
                            "req": req, "capacity_rps": cap, "capacity_note": cap_note,
                            "cost": (lambda vol, req=req, cap=cap: vllm_month(vol, req, cap, v, t, rate, spot)),
                            "basis": f"{v['instance_type']} ${(v['spot_hourly'] if spot else v['hourly'])}/h + ${v['fixed_monthly']}/month fixed"})

    table = []
    for o in options:
        for vol in volumes:
            c = o["cost"](vol)
            table.append({"option": o["label"], "model": o["model"], "volume": vol, **{k: round(val, 4) for k, val in c.items()},
                          "per_1k_requests_usd": round(c["total_usd"] / vol * 1000, 4)})
    bes = []
    for a in (o for o in options if o["kind"] == "vllm"):
        for b in (o for o in options if o["kind"] == "bedrock"):
            vol = break_even(lambda x: a["cost"](x)["total_usd"], lambda x: b["cost"](x)["total_usd"])
            bes.append({"vllm": a["label"], "bedrock": b["label"], "volume": vol})
    chargeback = []
    for a in (o for o in options if o["kind"] == "vllm"):
        tokens_per_req = a["req"]["prompt_tokens"] + a["req"]["completion_tokens"]
        for vol in volumes:
            c = a["cost"](vol)
            if tokens_per_req:
                chargeback.append({"volume": vol, "usd_per_million_tokens": round((c["gpu_usd"] + c["fixed_usd"]) / (vol * tokens_per_req) * 1e6, 3)})
    return {"traffic": t, "options": options, "table": table, "break_even": bes, "chargeback": chargeback, "notes": notes,
            "pricing_as_of": pricing.get("as_of"), "platform_monthly": pricing["platform_monthly"]["amount"]}


def markdown(results: dict, model: dict, volumes: list[int]) -> str:
    t, opts = model["traffic"], model["options"]
    out = [f"# Cost benchmark: {fmt_n(volumes[0])} to {fmt_n(volumes[-1])} requests/month", "",
           f"Benchmark run {results.get('started')} to {results.get('finished')}: {results.get('questions')} questions "
           f"x {results.get('reps')} pass(es), max_tokens {results.get('max_tokens')}, through the gateway (guardrail on). "
           f"Prices as of {model['pricing_as_of']} (evals/benchmark/pricing.json).", "",
           "## Measured per request", "",
           "| Option | Model | Requests | Input tokens | Output tokens | Guardrail text units | LiteLLM charge (tokens + guardrail) | p50 / p95 latency | Quality |",
           "|---|---|---|---|---|---|---|---|---|"]
    for o in opts:
        r = o["req"]
        charged = fmt_usd(r["charged_usd"]) if r.get("charged_usd") is not None else "-"
        lat = f"{r['latency_p50_s']} / {r['latency_p95_s']} s" if r.get("latency_p50_s") is not None else "-"
        q = f"{r['quality']:.0%}" if r.get("quality") is not None else "-"
        out.append(f"| {o['label']} | {o['model']} | {r['n']} | {r['prompt_tokens']:.0f} | {r['completion_tokens']:.0f} | "
                   f"{r['guardrail_units']:.2f} | {charged} | {lat} | {q} |")
    for o in (o for o in opts if o["kind"] == "vllm"):
        out += ["", f"vLLM capacity per instance: {o['capacity_rps']:.2f} req/s ({o['capacity_note']})."]
    out += ["", "## Monthly cost", "",
            f"Traffic in {t['active_hours_per_month']} active hours/month, peak hour {t['peak_to_average']}x the average. "
            f"Shared platform (gateway, RDS, Redis, endpoints) is about ${model['platform_monthly']}/month on top of every option.", "",
            "| Volume | Option | Model tokens | GPU (instances) | vLLM fixed | Guardrail | **Total** | Per 1k requests |",
            "|---|---|---|---|---|---|---|---|"]
    for vol in volumes:
        rows = sorted((r for r in model["table"] if r["volume"] == vol), key=lambda r: r["total_usd"])
        for i, r in enumerate(rows):
            gpu = f"{fmt_usd(r['gpu_usd'])} ({r['gpu_instances']})" if r["gpu_instances"] else "-"
            best = " (cheapest)" if i == 0 and len(rows) > 1 else ""
            out.append(f"| {fmt_n(vol)} | {r['option']}{best} | {fmt_usd(r['model_usd']) if r['model_usd'] else '-'} | {gpu} | "
                       f"{fmt_usd(r['fixed_usd']) if r['fixed_usd'] else '-'} | {fmt_usd(r['guardrail_usd'])} | **{fmt_usd(r['total_usd'])}** | "
                       f"{fmt_usd(r['per_1k_requests_usd'])} |")
    if model["break_even"]:
        out += ["", "## Break-even", ""]
        for b in model["break_even"]:
            out.append(f"- {b['vllm']} is cheaper than {b['bedrock']} from about **{fmt_n(b['volume'])} requests/month**" if b["volume"]
                       else f"- {b['vllm']} stays more expensive than {b['bedrock']} up to 100M requests/month")
    if model["chargeback"]:
        out += ["", "## vLLM chargeback rate", "",
                "GPU + fixed cost spread over the tokens served: the rate to put in model_info of the `private` route "
                "(gateway/config.yaml) so tenant budgets reflect what the GPUs cost at your volume.", ""]
        out += [f"- {fmt_n(c['volume'])} requests/month: ${c['usd_per_million_tokens']} per 1M tokens (input + output)" for c in model["chargeback"]]
    out += ["", "## Notes", "",
            "- Bedrock cost grows linearly with volume; vLLM is a step function (whole GPUs) with a floor of one instance "
            "for all active hours plus the always-on ALB and endpoints.",
            "- The guardrail is billed per 1,000 characters per check, not per token, so for short calls on small models it "
            "can cost more than the model itself.",
            "- Token counts differ per model (different tokenizers and answer lengths), so each option uses its own measurements.",
            "- Quality is the share of expected words found in answers: a sanity check, not an evaluation."]
    out += [f"- {n}" for n in model["notes"]]
    return "\n".join(out) + "\n"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("results", type=Path)
    ap.add_argument("--pricing", type=Path, default=HERE / "pricing.json")
    ap.add_argument("--volumes", help="comma-separated monthly requests (default from pricing.json)")
    ap.add_argument("--active-hours", type=float, help="active hours per month (default from pricing.json)")
    ap.add_argument("--vllm-capacity-rps", type=float, help="requests/s per GPU instance, if vLLM was not measured")
    ap.add_argument("--spot", action="store_true", help="price GPU instances at the spot rate")
    args = ap.parse_args(argv)

    results = json.loads(args.results.read_text())
    pricing = json.loads(args.pricing.read_text())
    volumes = [int(x) for x in args.volumes.split(",")] if args.volumes else pricing["traffic"]["volumes"]
    model = build(results, pricing, volumes, args.active_hours, args.vllm_capacity_rps, args.spot)
    md = args.results.with_suffix(".md")
    md.write_text(markdown(results, model, volumes))
    with args.results.with_suffix(".csv").open("w", newline="") as f:
        fields = list(dict.fromkeys(k for row in model["table"] for k in row)) or ["option"]
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        w.writerows(model["table"])
    print(md.read_text())
    print(f"saved {md} and {args.results.with_suffix('.csv')}")
    return 0 if model["table"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
