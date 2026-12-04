import io
import json

import httpx
import pytest
from fastapi.testclient import TestClient
from langgraph.checkpoint.memory import InMemorySaver

import app.main as main
from app.backends import GatewayBackend, LambdaBackend, SigV4Auth, ToolBackendError
from app.graph import build_graph
from app.service import AgentService
from tests.fakes import FakeBackend, ScriptedChatModel, ai, call


# ---------------------------------------------------------------- HTTP contract (AgentCore + ALB)


@pytest.fixture
def client(monkeypatch):
    model = ScriptedChatModel(script=[], seen=[])
    service = AgentService(build_graph(model, FakeBackend(), InMemorySaver()))
    monkeypatch.setattr(main, "_service", service)
    return TestClient(main.app), model


def test_ping_is_agentcore_shaped(client):
    c, _ = client
    assert c.get("/ping").json() == {"status": "Healthy"}


def test_invocation_round_trip_with_session_header(client):
    c, model = client
    model.script += [ai("", call("draft_ticket", {"customer_id": "C0001", "subject": "Router", "body": "Drops every hour"}, "x1"))]
    r = c.post("/invocations", json={"prompt": "ticket"}, headers={main.SESSION_HEADER: "session-0123456789-0123456789-abcd"})
    assert r.status_code == 200
    body = r.json()
    assert body["thread_id"] == "session-0123456789-0123456789-abcd" and body["status"] == "awaiting_approval"

    assert c.post("/invocations", json={"prompt": "again", "thread_id": body["thread_id"]}).status_code == 409
    model.script += [ai("Created.")]
    r = c.post("/invocations", json={"thread_id": body["thread_id"], "resume": {"approved": True}})
    assert r.status_code == 200 and r.json()["answer"] == "Created."
    assert c.post("/invocations", json={}).status_code == 400


def test_init_failure_is_503_and_retried(monkeypatch):
    monkeypatch.setattr(main, "_service", None)
    monkeypatch.setattr(main, "build_service", lambda: (_ for _ in ()).throw(RuntimeError("set GATEWAY_API_KEY")))
    c = TestClient(main.app)
    r = c.post("/invocations", json={"prompt": "hi"})
    assert r.status_code == 503 and "GATEWAY_API_KEY" in r.json()["detail"]
    assert c.get("/ping").status_code == 200


# ---------------------------------------------------------------- Lambda backend


class FakeLambda:
    def __init__(self, payload, error=None):
        self.payload, self.error, self.requests = payload, error, []

    def invoke(self, **kw):
        self.requests.append(kw)
        out = {"Payload": io.BytesIO(json.dumps(self.payload).encode())}
        if self.error:
            out["FunctionError"] = self.error
        return out


def test_lambda_backend_payload_and_errors():
    fake = FakeLambda({"customer_id": "C0001"})
    assert LambdaBackend("tool-dev-", client=fake).call("get_customer", {"customer_id": "C0001", "email": None}) == {"customer_id": "C0001"}
    assert fake.requests[0]["FunctionName"] == "tool-dev-get-customer", "one function (and IAM role) per tool"
    assert json.loads(fake.requests[0]["Payload"]) == {"tool": "get_customer", "arguments": {"customer_id": "C0001"}}
    with pytest.raises(ToolBackendError):
        LambdaBackend("tool-dev-", client=fake).call("drop_tables", {})
    with pytest.raises(ToolBackendError):
        LambdaBackend("f", client=FakeLambda({"errorMessage": "boom"}, error="Unhandled")).call("get_orders", {})


# ---------------------------------------------------------------- AgentCore Gateway (MCP) backend


class NoAuth(httpx.Auth):
    def auth_flow(self, request):
        yield request


def gateway_transport(sse=False, deny=False):
    seen = []

    def handler(request: httpx.Request):
        msg = json.loads(request.content)
        seen.append((msg["method"], request.headers.get("mcp-session-id")))
        if deny:
            return httpx.Response(403, text="AccessDenied")
        if "id" not in msg:
            return httpx.Response(202)
        if msg["method"] == "initialize":
            result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "gw"}}
        elif msg["method"] == "tools/list":
            result = {"tools": [{"name": f"{t.replace('_', '-')}___{t}"} for t in ("get_customer", "get_orders", "create_ticket")]}
        else:
            assert msg["params"]["name"] == "get-customer___get_customer"
            result = {"content": [{"type": "text", "text": json.dumps({"customer_id": msg["params"]["arguments"]["customer_id"]})}]}
        reply = {"jsonrpc": "2.0", "id": msg["id"], "result": result}
        if sse:
            return httpx.Response(200, headers={"content-type": "text/event-stream", "mcp-session-id": "s-1"}, text=f"event: message\ndata: {json.dumps(reply)}\n\n")
        return httpx.Response(200, json=reply, headers={"mcp-session-id": "s-1"})

    return httpx.MockTransport(handler), seen


@pytest.mark.parametrize("sse", [False, True])
def test_gateway_backend_maps_prefixed_tool_names(sse):
    transport, seen = gateway_transport(sse=sse)
    gw = GatewayBackend("https://gw.example/mcp", "us-east-1", http=httpx.Client(transport=transport), auth=NoAuth())
    assert gw.call("get_customer", {"customer_id": "C0001", "email": None}) == {"customer_id": "C0001"}
    assert [m for m, _ in seen] == ["initialize", "notifications/initialized", "tools/list", "tools/call"]
    assert seen[-1][1] == "s-1", "the session id from initialize is sent back"
    with pytest.raises(ToolBackendError, match="not exposed"):
        gw.call("get_tickets", {"customer_id": "C0001"})


def test_gateway_backend_denied():
    transport, _ = gateway_transport(deny=True)
    gw = GatewayBackend("https://gw.example/mcp", "us-east-1", http=httpx.Client(transport=transport), auth=NoAuth())
    with pytest.raises(ToolBackendError, match="InvokeGateway"):
        gw.call("get_customer", {"customer_id": "C0001"})


def test_sigv4_signs_for_bedrock_agentcore(monkeypatch):
    import boto3

    monkeypatch.setenv("AWS_ACCESS_KEY_ID", "AKIDEXAMPLE")
    monkeypatch.setenv("AWS_SECRET_ACCESS_KEY", "secret")
    captured = {}

    def handler(request):
        captured.update(request.headers)
        return httpx.Response(200, json={"jsonrpc": "2.0", "id": 1, "result": {}})

    http = httpx.Client(transport=httpx.MockTransport(handler))
    http.post("https://gw.example/mcp", content=b"{}", headers={"Content-Type": "application/json"}, auth=SigV4Auth("us-east-1", session=boto3.Session()))
    assert "/us-east-1/bedrock-agentcore/aws4_request" in captured["authorization"]
    assert "x-amz-date" in captured


def test_diagnostics_action_bypasses_agent_init(monkeypatch):
    import app.diagnostics as diag

    monkeypatch.setattr(main, "_service", None)
    monkeypatch.setattr(main, "build_service", lambda: (_ for _ in ()).throw(AssertionError("must not build the graph")))
    monkeypatch.setattr(diag, "run", lambda: {"all_ok": False, "checks": [{"check": "postgres tcp", "ok": False, "seconds": 5.0, "error": "timeout"}]})
    r = TestClient(main.app).post("/invocations", json={"action": "diagnostics"})
    assert r.status_code == 200 and r.json()["checks"][0]["check"] == "postgres tcp"


def test_gateway_backend_uses_negotiated_protocol_version():
    """The gateway answers initialize with the version it supports and rejects any other later (400, -32022)."""
    seen = []

    def handler(request: httpx.Request):
        msg = json.loads(request.content)
        version = request.headers.get("mcp-protocol-version")
        seen.append((msg["method"], version))
        if msg["method"] != "initialize" and version != "2025-03-26":
            return httpx.Response(400, json={"jsonrpc": "2.0", "id": msg.get("id"), "error": {"code": -32022, "message": "Unsupported protocol version", "data": {"supported": ["2025-03-26"]}}})
        if "id" not in msg:
            return httpx.Response(202)
        if msg["method"] == "initialize":
            result = {"protocolVersion": "2025-03-26", "capabilities": {"tools": {}}}
        elif msg["method"] == "tools/list":
            result = {"tools": [{"name": "get-customer___get_customer"}]}
        else:
            result = {"content": [{"type": "text", "text": json.dumps({"customer_id": "C0001"})}]}
        return httpx.Response(200, json={"jsonrpc": "2.0", "id": msg["id"], "result": result})

    gw = GatewayBackend("https://gw.example/mcp", "us-east-1", http=httpx.Client(transport=httpx.MockTransport(handler)), auth=NoAuth())
    assert gw.call("get_customer", {"customer_id": "C0001"}) == {"customer_id": "C0001"}
    assert gw.protocol_version == "2025-03-26"
    assert all(v == "2025-03-26" for m, v in seen if m != "initialize")


def test_gateway_http_error_includes_body():
    def handler(request):
        return httpx.Response(400, json={"error": {"code": -32022, "message": "Unsupported protocol version"}})

    gw = GatewayBackend("https://gw.example/mcp", "us-east-1", http=httpx.Client(transport=httpx.MockTransport(handler)), auth=NoAuth())
    with pytest.raises(ToolBackendError, match="-32022"):
        gw.call("get_customer", {"customer_id": "C0001"})


# ---------------------------------------------------------------- Phase 5: Cognito ID tokens (AUTH_MODE=jwt)


@pytest.fixture
def cognito(monkeypatch):
    """A fake user pool: RSA key, JWKS in the environment, and a token factory."""
    import time

    import jwt
    from cryptography.hazmat.primitives.asymmetric import rsa

    from app import identity

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    jwk = json.loads(jwt.algorithms.RSAAlgorithm.to_jwk(key.public_key()))
    jwk.update(kid="k1", alg="RS256", use="sig")
    issuer = "https://cognito-idp.us-east-1.amazonaws.com/us-east-1_TEST"
    monkeypatch.setenv("AUTH_MODE", "jwt")
    monkeypatch.setenv("TRUST_LOCALHOST", "false")
    monkeypatch.setenv("COGNITO_JWKS", json.dumps({"keys": [jwk]}))
    monkeypatch.setenv("COGNITO_ISSUER", issuer)
    monkeypatch.setenv("COGNITO_CLIENT_ID", "client-123")
    identity._keys.cache_clear()

    def token(sub="sub-alice", email="alice@example.com", groups=("agents",), signing_key=key, **overrides):
        now = int(time.time())
        claims = {"sub": sub, "email": email, "email_verified": True, "cognito:groups": list(groups), "token_use": "id",
                  "aud": "client-123", "iss": issuer, "iat": now, "exp": now + 3600, **overrides}
        return {"authorization": "Bearer " + jwt.encode(claims, signing_key, algorithm="RS256", headers={"kid": "k1"})}

    yield token
    identity._keys.cache_clear()


def test_jwt_mode_requires_valid_token_and_enforces_approvers(client, cognito):
    c, model = client
    assert c.post("/invocations", json={"prompt": "hi"}).status_code == 401
    alice, bob = cognito(), cognito(sub="sub-bob", email="Bob@Example.com", groups=("agents", "approvers"))

    model.script += [ai("", call("draft_ticket", {"customer_id": "C0001", "subject": "Router", "body": "Drops every hour"}, "x1"))]
    r = c.post("/invocations", json={"prompt": "ticket", "thread_id": "t-1"}, headers=alice)
    assert r.status_code == 200 and r.json()["status"] == "awaiting_approval"
    assert r.json()["tools_used"] == ["draft_ticket"] and r.json()["tool_results"] == [], "raw tool output only for services"
    assert c.post("/invocations", json={"thread_id": "t-1", "resume": {"approved": True}}, headers=alice).status_code == 403
    assert c.post("/invocations", json={"thread_id": "t-1", "resume": {"approved": True}}, headers=bob).status_code == 409
    assert c.post("/invocations", json={"action": "diagnostics"}, headers=alice).status_code == 403


@pytest.mark.parametrize("change,reason", [
    ({"exp": 1}, "expired"),
    ({"aud": "other-client"}, "(?i)audience"),
    ({"iss": "https://evil.example"}, "(?i)issuer"),
    ({"token_use": "access"}, "ID token"),
    ({"email_verified": False}, "verified e-mail"),
])
def test_bad_tokens_are_rejected(cognito, change, reason):
    from app import identity

    with pytest.raises(identity.Unauthenticated, match=reason):
        identity.from_request(cognito(**change), "10.0.0.9")


def test_forged_signature_and_unsigned_tokens_are_rejected(cognito):
    import jwt
    from cryptography.hazmat.primitives.asymmetric import rsa

    from app import identity

    attacker = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    with pytest.raises(identity.Unauthenticated, match="invalid token"):
        identity.from_request(cognito(signing_key=attacker), "10.0.0.9")
    unsigned = jwt.encode({"sub": "x", "token_use": "id"}, None, algorithm="none", headers={"kid": "k1"})
    with pytest.raises(identity.Unauthenticated):
        identity.from_request({"authorization": f"Bearer {unsigned}"}, "10.0.0.9")


def test_identity_modes(cognito, monkeypatch):
    from app import identity

    who = identity.from_request(cognito(email="A@B.io", groups=("approvers",)), "10.0.0.9")
    assert who.can_approve and who.approver_id == "a@b.io"
    with pytest.raises(identity.Unauthenticated):
        identity.from_request({}, "127.0.0.1")  # localhost not trusted unless TRUST_LOCALHOST
    monkeypatch.setenv("TRUST_LOCALHOST", "true")
    assert identity.from_request({}, "127.0.0.1").approver_id == "service:in-task"
    with pytest.raises(identity.Unauthenticated):
        identity.from_request({}, "10.20.1.5")  # only localhost is trusted, never the network
    monkeypatch.setenv("AUTH_MODE", "iam")
    assert identity.from_request({}, None).approver_id == "service:agentcore"


def test_agent_rules_match_the_lambda_validator():
    """The agent's pre-checks and the Lambdas' authoritative checks must agree."""
    import importlib.util
    import pathlib

    from app import tool_rules

    path = pathlib.Path(__file__).resolve().parents[2] / "mock-tools" / "mock_tools" / "validation.py"
    spec = importlib.util.spec_from_file_location("lambda_validation", path)
    lam = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(lam)
    assert (tool_rules.CUSTOMER_ID, tool_rules.ORDER_ID, tool_rules.EMAIL) == (lam.CUSTOMER_ID, lam.ORDER_ID, lam.EMAIL)
    assert tool_rules.ORDER_STATUSES == lam.ORDER_STATUSES and tool_rules.PRIORITIES == lam.PRIORITIES
    sd, ct = lam.SPEC["search_docs"], lam.SPEC["create_ticket"]
    assert (sd["query"]["min"], sd["query"]["max"]) == tool_rules.QUERY_LEN and (sd["k"]["min"], sd["k"]["max"]) == tool_rules.K_RANGE
    assert (ct["subject"]["min"], ct["subject"]["max"]) == tool_rules.SUBJECT_LEN and (ct["body"]["min"], ct["body"]["max"]) == tool_rules.BODY_LEN
