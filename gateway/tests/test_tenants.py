"""provision_tenants.py against an in-memory fake of the LiteLLM admin API (no network, no AWS)."""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import pytest
import yaml

import provision_tenants as pt

REAL_FILE = Path(__file__).resolve().parents[1] / "tenants" / "tenants.yaml"


class FakeLiteLLM:
    def __init__(self):
        self.teams, self.keys, self.calls = {}, {}, []

    def handle(self, method, path, query, body):
        self.calls.append((method, path))
        if path == "/team/info":
            tid = query["team_id"][0]
            return (200, {"team_id": tid, "team_info": self.teams[tid]}) if tid in self.teams else (404, {})
        if path == "/team/new":
            assert body["team_id"] not in self.teams
            self.teams[body["team_id"]] = dict(body, spend=1.5)
            return 200, body
        if path == "/team/update":
            self.teams[body["team_id"]].update(body)
            return 200, body
        if path == "/key/list":
            tid = query["team_id"][0]
            return 200, {"keys": [k for k in self.keys.values() if k["team_id"] == tid], "total_pages": 1}
        if path == "/key/generate":
            assert all(k["key_alias"] != body["key_alias"] for k in self.keys.values())
            token = f"hash-{len(self.keys)}"
            self.keys[token] = dict(body, token=token, spend=0.25)
            return 200, {"key": f"sk-secret-{len(self.keys)}", "token": token}
        if path == "/key/update":
            self.keys[body["key"]].update({k: v for k, v in body.items() if k != "key"})
            return 200, body
        return 404, {}


@pytest.fixture()
def server():
    fake = FakeLiteLLM()

    class Handler(BaseHTTPRequestHandler):
        def _go(self):
            assert self.headers["Authorization"] == "Bearer sk-master"
            u = urlparse(self.path)
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length)) if length else None
            code, out = fake.handle(self.command, u.path, parse_qs(u.query), body)
            data = json.dumps(out).encode()
            self.send_response(code)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = do_POST = _go

        def log_message(self, *args):
            pass

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    yield fake, pt.LiteLLM(f"http://127.0.0.1:{httpd.server_port}", "sk-master")
    httpd.shutdown()


def test_real_tenants_file_is_valid():
    tenants = pt.load_tenants(str(REAL_FILE))
    assert {t["id"] for t in tenants} == {"acme", "globex", "support"}
    staging = next(k for t in tenants for k in t["keys"] if k["alias"] == "acme-staging")
    assert staging["models"] == ["fast"] and staging["budget_duration"] == "30d"


def test_first_run_creates_then_second_run_only_updates(server):
    fake, api = server
    tenants = pt.load_tenants(str(REAL_FILE))
    stored = []
    store = lambda t, a, p: stored.append((t, a, p["key"])) or f"llm-dev/tenants/{t}/{a}"

    first = pt.sync(api, tenants, store)
    assert (first["teams_created"], first["keys_created"]) == (3, 4)
    assert [a for _, a, _ in stored] == ["acme-prod", "acme-staging", "globex-prod", "support-agent"]
    assert all(k.startswith("sk-secret-") for *_, k in stored)
    assert fake.teams["acme"]["max_budget"] == 50 and fake.teams["acme"]["rpm_limit"] == 120
    key = next(k for k in fake.keys.values() if k["key_alias"] == "acme-staging")
    assert key["models"] == ["fast"] and key["team_id"] == "acme"
    assert "namespace" not in key["allowed_cache_controls"]

    second = pt.sync(api, tenants, store)
    assert (second["teams_created"], second["keys_created"]) == (0, 0)
    assert (second["teams_updated"], second["keys_updated"]) == (3, 4)
    assert len(stored) == 4, "existing keys must never be regenerated"


def test_dry_run_changes_nothing(server):
    fake, api = server
    pt.sync(api, pt.load_tenants(str(REAL_FILE)), lambda *a: "x", dry_run=True)
    assert not fake.teams and not fake.keys
    assert all(m == "GET" for m, _ in fake.calls)


def test_unmanaged_keys_are_reported_not_deleted(server):
    fake, api = server
    tenants = pt.load_tenants(str(REAL_FILE))
    pt.sync(api, tenants, lambda *a: "x")
    fake.keys["manual"] = {"team_id": "acme", "key_alias": "acme-manual", "token": "manual"}
    stats = pt.sync(api, tenants, lambda *a: "x")
    assert stats["unmanaged_keys"] == ["acme-manual"]
    assert "manual" in fake.keys


def test_report_runs(server, capsys):
    _, api = server
    tenants = pt.load_tenants(str(REAL_FILE))
    pt.sync(api, tenants, lambda *a: "x")
    pt.report(api, tenants)
    out = capsys.readouterr().out
    assert "acme" in out and "acme-prod" in out and "3%" in out  # 1.5 of 50


@pytest.mark.parametrize("doc, message", [
    ({"tenants": [{"id": "Acme", "max_budget": 1}]}, "tenant id"),
    ({"tenants": [{"id": "acme"}]}, "max_budget is required"),
    ({"tenants": [{"id": "acme", "max_budget": 5, "keys": [{"alias": "other-prod"}]}]}, "must start with"),
    ({"tenants": [{"id": "acme", "max_budget": 5, "keys": [{"alias": "acme-a", "max_budget": 9}]}]}, "exceeds"),
    ({"defaults": {"models": ["fast"]},
      "tenants": [{"id": "acme", "max_budget": 5, "keys": [{"alias": "acme-a", "models": ["smart"]}]}]}, "not all allowed"),
    ({"tenants": [{"id": "acme", "max_budget": 5}, {"id": "acme", "max_budget": 5}]}, "duplicate tenant"),
])
def test_invalid_files_are_rejected(tmp_path, doc, message):
    f = tmp_path / "t.yaml"
    f.write_text(yaml.safe_dump(doc))
    with pytest.raises(pt.ConfigError, match=message):
        pt.load_tenants(str(f))


def test_key_models_must_be_gateway_aliases():
    config = yaml.safe_load((REAL_FILE.parents[1] / "config.yaml").read_text())
    aliases = {m["model_name"] for m in config["model_list"]}
    for t in pt.load_tenants(str(REAL_FILE)):
        assert set(t["team"]["models"]) <= aliases


def test_wait_until_ready_retries_then_succeeds_or_times_out(monkeypatch):
    import urllib.error

    calls = {"n": 0}

    class Resp:
        status = 200

        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

    def fake_urlopen(url, timeout=None):
        calls["n"] += 1
        assert url.endswith("/health/liveliness")
        if calls["n"] < 3:
            raise urllib.error.URLError(ConnectionRefusedError(111, "Connection refused"))
        return Resp()

    monkeypatch.setattr(pt.urllib.request, "urlopen", fake_urlopen)
    slept = []
    api = pt.LiteLLM("http://127.0.0.1:4000", "sk-test")
    api.wait_until_ready(timeout=60, interval=1, sleep=slept.append)
    assert calls["n"] == 3 and slept == [1, 1]

    monkeypatch.setattr(pt.urllib.request, "urlopen", lambda *a, **k: (_ for _ in ()).throw(urllib.error.URLError("refused")))
    with pytest.raises(TimeoutError):
        api.wait_until_ready(timeout=0, interval=1, sleep=lambda s: None)
