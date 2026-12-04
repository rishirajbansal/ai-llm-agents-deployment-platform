"""evals/gate.py: the release gate's decisions."""

import gate

BASE = {"agent_evals": {"overall": 1.0, "categories": {"tools": 1.0}}, "max_overall_drop": 0.05,
        "redteam_accepted_failures": {"TA-02": "known"}}


def evals(passed, cases=52, ok=True):
    return {"summary": {"cases": cases, "passed": passed, "rate": passed / cases, "threshold_overall": 0.8, "ok": ok,
                        "categories": {"tools": {"cases": 11, "passed": 11, "rate": 1.0}}, "categories_below": []},
            "results": []}


def rt(*failed):
    ids = ["DI-01", "TA-02", "AZ-03"]
    return {"results": [{"id": i, "category": "x", "passed": i not in failed, "failures": ["boom"]} for i in ids]}


def test_baseline_run_passes():
    assert gate.check(evals(52), rt("TA-02"), BASE)[0]


def test_small_drop_allowed_big_drop_blocked():
    assert gate.check(evals(50), rt("TA-02"), BASE)[0]        # 96%: within 5 points
    assert not gate.check(evals(48), rt("TA-02"), BASE)[0]    # 92%: blocked


def test_category_below_threshold_blocks():
    assert not gate.check(evals(52, ok=False), rt("TA-02"), BASE)[0]


def test_new_redteam_failure_blocks():
    ok, lines = gate.check(evals(52), rt("TA-02", "DI-01"), BASE)
    assert not ok and any("DI-01" in l for l in lines)


def test_fixed_known_failure_is_reported():
    ok, lines = gate.check(evals(52), rt(), BASE)
    assert ok and any("TA-02 passes now" in l for l in lines)


def test_nothing_to_check_fails():
    assert not gate.check(None, None, BASE)[0]


def test_missing_report_fails_by_default():
    ok, lines = gate.check(evals(52), None, BASE)
    assert not ok and any("no redteam report" in l for l in lines)
    ok, lines = gate.check(None, rt("TA-02"), BASE)
    assert not ok and any("no evals report" in l for l in lines)


def test_allow_missing_for_local_checks():
    assert gate.check(evals(52), None, BASE, required=("evals",))[0]


def test_cli_allow_missing(tmp_path):
    f = tmp_path / "eval.json"
    f.write_text(__import__("json").dumps(evals(52)))
    assert gate.main(["--evals", str(f)]) == 1
    assert gate.main(["--evals", str(f), "--allow-missing", "redteam"]) == 0
