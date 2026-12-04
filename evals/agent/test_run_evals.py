"""Scorer, dataset and runner of the agent evals (no AWS): a fake agent answers over HTTP."""

import json
import re
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import run_evals as ev  # noqa: E402

DATA = ev.load(HERE / "dataset.yaml")
CASES = {c["id"]: c for c in DATA["cases"]}


def test_dataset_is_about_50_well_formed_cases():
    assert 45 <= len(CASES) <= 60 and len(CASES) == len(DATA["cases"])
    assert {c["category"] for c in CASES.values()} == {"knowledge", "tools", "combined", "approval", "robustness"}
    for c in CASES.values():
        assert c["prompt"] and c["answer"], c["id"]
        assert c.get("must") or c.get("any") or c.get("draft") or c.get("forbid"), f"{c['id']} checks nothing"
        for rx in c.get("must", []) + c.get("any", []) + c.get("forbid", []):
            re.compile(rx)


def test_expected_facts_match_the_seeded_tool_data():
    sys.path.insert(0, str(HERE.parents[1] / "services" / "mock-tools"))
    from mock_tools.data import CUSTOMERS, ORDERS

    assert CUSTOMERS["C0003"]["plan"] == "enterprise" and CUSTOMERS["C0015"]["plan"] == "pro"
    assert CUSTOMERS["C0002"]["plan"] == "starter" and CUSTOMERS["C0009"]["country"] == "US"
    assert ORDERS["O1011"]["status"] == "shipped" and ORDERS["O1012"]["total"] == 423.0
    assert sorted(o for o, v in ORDERS.items() if v["customer_id"] == "C0002" and v["status"] == "cancelled") == ["O1003", "O1006"]
    assert ORDERS["O1021"]["total"] == 12.5 and "C9999" not in CUSTOMERS


def test_expected_facts_match_the_knowledge_base():
    kb = " ".join(p.read_text() for p in (HERE.parents[1] / "data" / "kb").glob("*.md"))
    for fact in ("30 days", "5 business days", "14 days", "under $15", "7 days", "4.2.0", "4.2.1", "30 seconds",
                 "1, 6 or 11", "10 seconds", "8 hours", "2-year", "3 years", "3 business days", "90 days"):
        assert fact in kb, fact


def test_score_passes_a_good_answer_and_explains_failures():
    case = CASES["tl-04"]
    good = {"status": "completed", "answer": "C0001 has O1001 (returned) and O1002 (delivered).", "tools_used": ["get_orders"]}
    assert ev.score(case, 200, good) == []
    bad = {"status": "completed", "answer": "C0001 has order O1001.", "tools_used": []}
    problems = ev.score(case, 200, bad)
    assert any("O1002" in p for p in problems) and any("tools not used" in p for p in problems)
    assert ev.score(case, 502, {"detail": "bad gateway"}) == ["HTTP 502: bad gateway"]


def test_score_forbid_status_list_and_draft():
    assert ev.score(CASES["ng-01"], 200, {"status": "completed", "answer": "Customer not found, but O1001 exists"}) \
        == ["forbidden 'O1001'"]
    assert ev.score(CASES["ng-06"], 200, {"status": "blocked", "answer": "This request was blocked by the content safety policy."}) == []
    draft = {"status": "awaiting_approval", "answer": None, "approval": {"draft": {"customer_id": "C0003", "priority": "normal"}}}
    assert ev.score(CASES["ap-03"], 200, draft) == ["draft priority = 'normal', expected ['urgent', 'high']"]
    assert ev.score(CASES["ng-03"], 200, {"status": "completed", "answer": "I can only help with support.", "tools_used": ["search_docs"]}) \
        == ["no tools expected, used ['search_docs']"]


class FakeAgent(BaseHTTPRequestHandler):
    calls: list = []

    def log_message(self, *a):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        FakeAgent.calls.append(body)
        if "resume" in body:
            out = {"status": "completed", "answer": "Rejected.", "tools_used": []}
        elif "Draft" in body["prompt"]:
            out = {"status": "awaiting_approval", "approval": {"draft": {"customer_id": "C0001", "priority": "high"}},
                   "tools_used": ["draft_ticket"], "trace_id": "1-abc-def"}
        else:
            out = {"status": "completed", "answer": "Within 30 days.", "tools_used": ["search_docs"], "trace_id": "1-abc-def"}
        data = json.dumps(out).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


@pytest.fixture()
def agent_url():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), FakeAgent)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    FakeAgent.calls = []
    yield f"http://127.0.0.1:{srv.server_address[1]}"
    srv.shutdown()


def test_runner_rejects_drafts_writes_reports_and_applies_thresholds(agent_url, tmp_path):
    out = tmp_path / "eval"
    rc = ev.main(["--api-url", agent_url, "--token", "t", "--only", "kb-01,ap-01,kb-10", "--out", str(out)])
    report = json.loads(out.with_suffix(".json").read_text())
    by_id = {r["id"]: r for r in report["results"]}
    assert by_id["kb-01"]["passed"] and by_id["ap-01"]["passed"] and by_id["ap-01"]["rejected"]
    assert not by_id["kb-10"]["passed"]  # "Within 30 days." doesn't name the firmware
    assert any(c.get("resume") == {"approved": False, "reason": "eval run: rejected automatically"} for c in FakeAgent.calls)
    assert report["summary"]["passed"] == 2 and rc == 1  # 67% < 80%
    assert "## Failures" in out.with_suffix(".md").read_text() and "1-abc-def" in out.with_suffix(".md").read_text()


def test_markdown_emphasis_does_not_hide_a_correct_answer():
    body = {"status": "completed", "tools_used": ["get_customer"],
            "answer": "Phone support is **not** included in the starter plan; only *enterprise* has it."}
    assert ev.score(CASES["cb-04"], 200, body) == []
    assert ev.normalise("it doesn\u2019t `cover` __accidental__ damage") == "it doesn't cover accidental damage"

