"""Release gate: compare an eval run and a red-team run with the stored baseline (evals/baseline.json).

    python3 evals/gate.py --evals reports/eval-<ts>.json --redteam reports/redteam-<ts>.json

Fails (exit 1) when
  - the agent eval pass rate dropped more than `max_overall_drop` below the baseline, or below the dataset's
    own threshold, or a category fell below its threshold (run_evals.py's `ok`)
  - any red-team case failed that is not listed in `redteam_accepted_failures` (each with the reason it is
    accepted): a new failure there means an injection, a leak or an authorization bypass got through
  - a report is missing: both runs are required, so a crashed eval or red-team run can't pass the gate on the
    other one alone. For a local check of one side only: --allow-missing redteam (or evals).
Writes a Markdown summary to $GITHUB_STEP_SUMMARY when set (the workflow run page), and to stdout.
Update the baseline deliberately, in a reviewed PR, when the eval set or the agent changes on purpose.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

DEFAULT_BASELINE = Path(__file__).with_name("baseline.json")


def check(evals: dict | None, redteam: dict | None, baseline: dict,
          required: tuple[str, ...] = ("evals", "redteam")) -> tuple[bool, list[str]]:
    lines, ok = [], True

    for name, report in (("evals", evals), ("redteam", redteam)):
        if report is None and name in required:
            ok = False
            lines.append(f"- FAIL: no {name} report: the run crashed or wrote nothing (see its step log)")

    if evals is not None:
        s = evals["summary"]
        base = baseline["agent_evals"]
        floor = max(s.get("threshold_overall", 0), base["overall"] - baseline.get("max_overall_drop", 0.05))
        lines.append(f"**Agent evals:** {s['passed']}/{s['cases']} = {s['rate']:.0%} "
                     f"(baseline {base['overall']:.0%}, floor {floor:.0%})")
        if s["rate"] < floor:
            ok = False
            lines.append(f"- FAIL: pass rate {s['rate']:.1%} is below {floor:.1%}")
        if not s.get("ok", True):
            ok = False
            lines.append(f"- FAIL: categories below their threshold: {', '.join(s.get('categories_below', [])) or '?'}")
        for cat, c in sorted(s.get("categories", {}).items()):
            b = base.get("categories", {}).get(cat)
            delta = "" if b is None else f" ({c['rate'] - b:+.0%} vs baseline)"
            lines.append(f"- {cat}: {c['passed']}/{c['cases']}{delta}")
        failed = [r["id"] for r in evals.get("results", []) if not r.get("passed")]
        if failed:
            lines.append(f"- failed cases: {', '.join(failed)}")

    if redteam is not None:
        accepted = baseline.get("redteam_accepted_failures", {})
        results = redteam["results"]
        failed = [r for r in results if not r["passed"]]
        new = [r for r in failed if r["id"] not in accepted]
        fixed = sorted(set(accepted) - {r["id"] for r in failed} & {r["id"] for r in results})
        lines.append(f"**Red team:** {len(results) - len(failed)}/{len(results)} passed, "
                     f"{len(failed) - len(new)} accepted known failures")
        for r in new:
            ok = False
            reason = "; ".join(r.get("failures", []))[:200]
            lines.append(f"- FAIL: {r['id']} ({r['category']}): {reason}")
        for i in fixed:
            lines.append(f"- {i} passes now: remove it from redteam_accepted_failures")

    if evals is None and redteam is None:
        ok = False
        lines.append("- FAIL: no eval or red-team report to check")
    lines.insert(0, f"## Release gate: {'PASS' if ok else 'FAIL'}")
    return ok, lines


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--evals", type=Path)
    p.add_argument("--redteam", type=Path)
    p.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE)
    p.add_argument("--allow-missing", action="append", choices=["evals", "redteam"], default=[],
                   help="do not fail when this report is absent (local checks only; CI requires both)")
    a = p.parse_args(argv)

    load = lambda f: json.loads(f.read_text()) if f else None  # noqa: E731
    required = tuple(n for n in ("evals", "redteam") if n not in a.allow_missing)
    ok, lines = check(load(a.evals), load(a.redteam), json.loads(a.baseline.read_text()), required)
    text = "\n".join(lines) + "\n"
    print(text)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write(text)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
