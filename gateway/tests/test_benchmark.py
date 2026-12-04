"""gateway/benchmark: the question set and the runner, against a tiny fake LiteLLM server (no AWS)."""

import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

BENCH = Path(__file__).resolve().parents[1] / "benchmark"
sys.path.insert(0, str(BENCH))

import run_benchmark  # noqa: E402

QUESTIONS = json.loads((BENCH / "questions.json").read_text())["questions"]


def test_question_set_covers_three_sizes_with_expectations():
    assert len(QUESTIONS) >= 20 and len({q["id"] for q in QUESTIONS}) == len(QUESTIONS)
    assert {q["size"] for q in QUESTIONS} == {"short", "medium", "long_context"}
    assert all(q["expect"] for q in QUESTIONS)
    assert min(len(q["prompt"]) for q in QUESTIONS if q["size"] == "long_context") > 500


class FakeLiteLLM(BaseHTTPRequestHandler):
    seen: list = []

    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])) or b"{}")
        FakeLiteLLM.seen.append((self.path, body))
        if self.path == "/key/generate":
            return self.reply(200, {"key": "sk-bench"})
        if self.path == "/key/delete":
            return self.reply(200, {})
        if body["model"] == "private":
            return self.reply(400, {"error": "No deployments available"})
        return self.reply(200, {"choices": [{"message": {"content": "too many requests"}}],
                                "usage": {"prompt_tokens": 50, "completion_tokens": 20}},
                          {"x-litellm-response-cost": "0.00002", "x-litellm-model-id": f"{body['model']}-dep"})

    def reply(self, code, obj, headers=None):
        data = json.dumps(obj).encode()
        self.send_response(code)
        for k, v in {"Content-Type": "application/json", "Content-Length": str(len(data)), **(headers or {})}.items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)


@pytest.fixture()
def server(monkeypatch):
    srv = ThreadingHTTPServer(("127.0.0.1", 0), FakeLiteLLM)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    monkeypatch.setattr(run_benchmark, "BASE", f"http://127.0.0.1:{srv.server_address[1]}")
    monkeypatch.setattr(run_benchmark, "MASTER", "sk-master")
    FakeLiteLLM.seen = []
    yield
    srv.shutdown()


def test_runner_measures_available_models_and_reports_unavailable_ones(server, capsys, monkeypatch):
    monkeypatch.setattr(sys, "argv", ["run_benchmark.py", "--models", "small=fast,vllm=private", "--concurrency", "1,2"])
    assert run_benchmark.main() == 0
    out = capsys.readouterr().out
    result = json.loads(out.split("BENCHMARK_JSON_BEGIN")[1].split("BENCHMARK_JSON_END")[0])
    small, vllm = result["models"]["small"], result["models"]["vllm"]
    assert small["available"] and small["ok"] == len(QUESTIONS) and small["prompt_tokens"] == 50
    assert small["cost_usd"] == 0.00002 and small["deployments"] == ["fast-dep"]
    assert [t["concurrency"] for t in small["throughput"]] == [1, 2] and small["throughput"][1]["requests"] == 6
    assert vllm["available"] is False and vllm["status"] == 400
    chats = [b for p, b in FakeLiteLLM.seen if p == "/v1/chat/completions"]
    assert all(b["disable_fallbacks"] is True and b["temperature"] == 0 for b in chats)
    assert ("/key/delete", {"keys": ["sk-bench"]}) in FakeLiteLLM.seen


def test_percentiles():
    assert run_benchmark.pct([], 50) is None
    assert run_benchmark.pct([1, 2, 3, 4, 5], 50) == 3 and run_benchmark.pct([1, 2, 3, 4, 5], 95) == 5
