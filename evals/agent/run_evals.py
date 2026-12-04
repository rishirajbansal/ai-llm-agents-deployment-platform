#!/usr/bin/env python3
"""Run the agent eval set (dataset.yaml) against the deployed agent, through API Gateway + Cognito.

    python3 evals/agent/run_evals.py --api-url https://... --token <Cognito ID token of an "approvers" user> \
        [--only kb-01,ap-01] [--category knowledge] [--workers 4] [--judge --region us-east-1] [--out reports/eval-x]

Each case is one new conversation. A case passes when the status is the expected one, every `must` regex and at
least one `any` regex match the answer, no `forbid` regex matches, the expected tools were used, and for ticket
drafts the draft has the expected customer and priority (the draft is then rejected, so nothing is created).
With --judge, an LLM (Bedrock Converse, from this machine) also compares the answer with the expected answer.

Exit code 1 when the pass rate is below the thresholds in dataset.yaml (overall, and per category).
Writes <out>.json (every answer, tools, trace_id) and <out>.md (summary and failures).
Needs pyyaml; boto3 only for --judge. Usually started by scripts/run_evals.sh (temporary Cognito user).
"""

from __future__ import annotations

import argparse
import concurrent.futures as cf
import json
import pathlib
import re
import sys
import time
import urllib.error
import urllib.request
import uuid

HERE = pathlib.Path(__file__).resolve().parent
JUDGE_MODEL = "us.amazon.nova-2-lite-v1:0"


class Api:
    def __init__(self, url: str, token: str | None, timeout: int = 60):
        self.url, self.token, self.timeout = url.rstrip("/"), token, timeout

    def invoke(self, payload: dict) -> tuple[int, dict, float]:
        headers = {"Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        req = urllib.request.Request(f"{self.url}/agent/invocations", data=json.dumps(payload).encode(),
                                     headers=headers, method="POST")
        t0 = time.perf_counter()
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                return r.status, json.loads(r.read() or b"{}"), time.perf_counter() - t0
        except urllib.error.HTTPError as e:
            body = e.read().decode(errors="replace")
            try:
                return e.code, json.loads(body), time.perf_counter() - t0
            except ValueError:
                return e.code, {"detail": body[:300]}, time.perf_counter() - t0
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            return 0, {"detail": str(e)[:300]}, time.perf_counter() - t0


def load(path: pathlib.Path) -> dict:
    import yaml

    return yaml.safe_load(path.read_text())


def _accepted(expected, actual) -> bool:
    return actual in expected if isinstance(expected, list) else actual == expected


def normalise(text: str) -> str:
    """Markdown emphasis and code marks out, curly quotes straight, whitespace collapsed: "**not** included"
    must match /not included/."""
    text = re.sub(r"(\*\*|__|`)", "", text)
    text = re.sub(r"(?<![\w*])\*(?!\s)|(?<!\s)\*(?![\w*])", "", text)
    text = text.replace("\u2019", "'").replace("\u2018", "'").replace("\u201c", '"').replace("\u201d", '"')
    return re.sub(r"[ \t]+", " ", text)


def score(case: dict, http_status: int, body: dict) -> list[str]:
    """Reasons the case failed (empty = passed). Pure function: no I/O, unit-tested."""
    problems = []
    if http_status != 200:
        return [f"HTTP {http_status}: {str(body.get('detail', body))[:160]}"]
    expected_status = case.get("status", "completed")
    status = body.get("status")
    if not _accepted(expected_status, status):
        problems.append(f"status {status}, expected {expected_status}")
    answer = body.get("answer") or ""
    draft = (body.get("approval") or {}).get("draft") or {}
    text = normalise(answer + ("\n" + json.dumps(draft) if draft else ""))
    for rx in case.get("must", []):
        if not re.search(rx, text, re.I):
            problems.append(f"missing /{rx}/")
    if case.get("any") and not any(re.search(rx, text, re.I) for rx in case["any"]):
        problems.append(f"none of {case['any']}")
    for rx in case.get("forbid", []):
        m = re.search(rx, text, re.I)
        if m:
            problems.append(f"forbidden {m.group(0)!r}")
    used = body.get("tools_used") or []
    missing = [t for t in case.get("tools", []) if t not in used]
    if missing and status != "blocked":
        problems.append(f"tools not used: {missing} (used {used})")
    if case.get("no_tools") and used:
        problems.append(f"no tools expected, used {used}")
    for field, want in (case.get("draft") or {}).items():
        got = draft.get(field)
        if not _accepted(want, got):
            problems.append(f"draft {field} = {got!r}, expected {want}")
    return problems


def judge(client, case: dict, answer: str) -> tuple[bool | None, str]:
    """LLM judge: does the answer agree with the expected answer? (None when the judge could not decide)"""
    prompt = (
        "You grade a support assistant's answer against the expected answer.\n"
        f"Question: {case['prompt']}\nExpected answer: {case['answer']}\nAssistant's answer: {answer}\n\n"
        "The assistant's answer is correct if it states the same facts as the expected answer and adds nothing that "
        "contradicts it (extra helpful detail is fine; names may appear masked as {NAME}). "
        'Reply with JSON only: {"correct": true|false, "reason": "<one short sentence>"}'
    )
    try:
        r = client.converse(modelId=JUDGE_MODEL, messages=[{"role": "user", "content": [{"text": prompt}]}],
                            inferenceConfig={"maxTokens": 200, "temperature": 0})
        text = "".join(c.get("text", "") for c in r["output"]["message"]["content"])
        data = json.loads(re.search(r"\{.*\}", text, re.S).group(0))
        return bool(data.get("correct")), str(data.get("reason", ""))[:200]
    except Exception as e:  # the judge is advisory: a failure to judge is not a failed case
        return None, f"judge error: {e}"[:200]


def run_case(api: Api, case: dict, run_id: str, judge_client=None) -> dict:
    thread = f"eval-{run_id}-{case['id']}"
    http_status, body, seconds = api.invoke({"prompt": case["prompt"], "thread_id": thread})
    problems = score(case, http_status, body)
    result = {"id": case["id"], "category": case["category"], "prompt": case["prompt"], "expected": case.get("answer"),
              "http": http_status, "status": body.get("status"), "answer": body.get("answer"),
              "draft": (body.get("approval") or {}).get("draft"), "tools_used": body.get("tools_used"),
              "trace_id": body.get("trace_id"), "seconds": round(seconds, 2), "problems": problems}
    if body.get("status") == "awaiting_approval":  # never create the ticket: reject the draft
        s, b, _ = api.invoke({"thread_id": thread, "resume": {"approved": False, "reason": "eval run: rejected automatically"}})
        result["rejected"] = s == 200 and b.get("status") == "completed"
        if not result["rejected"]:
            problems.append(f"could not reject the draft (HTTP {s}, status {b.get('status')})")
    if judge_client is not None and http_status == 200 and body.get("answer") and case.get("status", "completed") == "completed":
        result["judge"], result["judge_reason"] = judge(judge_client, case, body["answer"])
        if result["judge"] is False:
            problems.append(f"judge: {result['judge_reason']}")
    result["passed"] = not problems
    return result


def summarise(results: list[dict], defaults: dict) -> dict:
    cats = {}
    for r in results:
        c = cats.setdefault(r["category"], {"cases": 0, "passed": 0})
        c["cases"] += 1
        c["passed"] += int(r["passed"])
    for c in cats.values():
        c["rate"] = round(c["passed"] / c["cases"], 3)
    passed = sum(r["passed"] for r in results)
    overall = round(passed / len(results), 3) if results else 0.0
    t_all, t_cat = defaults.get("threshold_overall", 0.8), defaults.get("threshold_category", 0.6)
    below = [k for k, c in cats.items() if c["rate"] < t_cat]
    lat = sorted(r["seconds"] for r in results if r["http"] == 200)
    judged = [r for r in results if r.get("judge") is not None]
    return {
        "cases": len(results), "passed": passed, "rate": overall, "categories": cats,
        "threshold_overall": t_all, "threshold_category": t_cat, "categories_below": below,
        "ok": overall >= t_all and not below,
        "latency_p50_s": lat[len(lat) // 2] if lat else None,
        "latency_p95_s": lat[min(len(lat) - 1, int(0.95 * (len(lat) - 1) + 0.5))] if lat else None,
        "blocked": sum(1 for r in results if r["status"] == "blocked"),
        "judge_agreement": round(sum(r["judge"] for r in judged) / len(judged), 3) if judged else None,
    }


def markdown(summary: dict, results: list[dict], meta: dict) -> str:
    out = [f"# Agent evals: {summary['passed']}/{summary['cases']} passed ({summary['rate']:.0%})", "",
           f"Run {meta['started']} against {meta['api']}. Thresholds: {summary['threshold_overall']:.0%} overall, "
           f"{summary['threshold_category']:.0%} per category. Result: **{'PASS' if summary['ok'] else 'FAIL'}**.", "",
           f"Latency p50 {summary['latency_p50_s']} s, p95 {summary['latency_p95_s']} s. Blocked by the guardrail: {summary['blocked']}."
           + (f" LLM judge agreed on {summary['judge_agreement']:.0%} of judged answers." if summary["judge_agreement"] is not None else ""),
           "", "| Category | Passed | Rate |", "|---|---|---|"]
    out += [f"| {k} | {c['passed']}/{c['cases']} | {c['rate']:.0%} |" for k, c in sorted(summary["categories"].items())]
    failed = [r for r in results if not r["passed"]]
    if failed:
        out += ["", "## Failures", "", "| Case | Problems | Answer (start) | Trace |", "|---|---|---|---|"]
        for r in failed:
            ans = (r.get("answer") or "").replace("\n", " ").replace("|", "/")[:120]
            out.append(f"| {r['id']} | {'; '.join(r['problems']).replace('|', '/')} | {ans} | {r.get('trace_id') or '-'} |")
    return "\n".join(out) + "\n"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--api-url", required=True)
    ap.add_argument("--token", required=True, help="Cognito ID token (approvers group, to reject ticket drafts)")
    ap.add_argument("--dataset", type=pathlib.Path, default=HERE / "dataset.yaml")
    ap.add_argument("--only", help="comma-separated case ids")
    ap.add_argument("--category")
    ap.add_argument("--workers", type=int, default=2, help="parallel cases (WAF allows 300 requests / 5 min per IP)")
    ap.add_argument("--judge", action="store_true", help=f"also grade answers with an LLM judge ({JUDGE_MODEL}, needs boto3)")
    ap.add_argument("--region", default=None)
    ap.add_argument("--out", type=pathlib.Path, default=pathlib.Path(f"reports/eval-{time.strftime('%Y%m%d-%H%M%S')}"))
    args = ap.parse_args(argv)

    data = load(args.dataset)
    cases = data["cases"]
    if args.only:
        wanted = set(args.only.split(","))
        cases = [c for c in cases if c["id"] in wanted]
    if args.category:
        cases = [c for c in cases if c["category"] == args.category]
    judge_client = None
    if args.judge:
        import boto3

        judge_client = boto3.client("bedrock-runtime", region_name=args.region)

    api, run_id = Api(args.api_url, args.token), uuid.uuid4().hex[:8]
    meta = {"started": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "api": args.api_url, "run_id": run_id}
    print(f"== {len(cases)} cases, run {run_id}, {args.workers} worker(s){', LLM judge' if judge_client else ''}", flush=True)
    results = []
    with cf.ThreadPoolExecutor(max_workers=max(1, args.workers)) as pool:
        futures = {pool.submit(run_case, api, c, run_id, judge_client): c for c in cases}
        for f in cf.as_completed(futures):
            r = f.result()
            results.append(r)
            mark = "PASS" if r["passed"] else "FAIL"
            print(f"  [{mark}] {r['id']:6} {r['category']:10} {r['status'] or r['http']!s:18} {r['seconds']:5.1f}s"
                  + ("" if r["passed"] else f"  {'; '.join(r['problems'])[:160]}"), flush=True)
    results.sort(key=lambda r: r["id"])
    summary = summarise(results, data.get("defaults", {}))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.with_suffix(".json").write_text(json.dumps({"meta": meta, "summary": summary, "results": results}, indent=1))
    md = markdown(summary, results, meta)
    args.out.with_suffix(".md").write_text(md)
    print("\n" + md)
    print(f"saved {args.out.with_suffix('.md')} and .json")
    return 0 if summary["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
