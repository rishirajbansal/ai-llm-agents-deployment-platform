"""Dependency checks with short timeouts, callable on any host.

AgentCore only exposes /invocations, so POST {"action": "diagnostics"} runs these checks there; on Fargate
GET /diagnostics does the same. Each check reports ok/error and seconds, so a hanging network path shows up
as a named timeout instead of a generic 502 from the runtime.
"""

from __future__ import annotations

import os
import socket
import time
import urllib.parse
import urllib.request

from app.config import settings

FAST = {"connect_timeout": 5, "read_timeout": 15, "retries": {"max_attempts": 1}}


def _client(service: str):
    import boto3
    from botocore.config import Config

    return boto3.client(service, region_name=settings().region, config=Config(**FAST))


def _tcp(host: str, port: int, timeout: float = 5.0) -> str:
    ip = socket.gethostbyname(host)
    with socket.create_connection((ip, port), timeout=timeout):
        return f"{host} -> {ip}:{port} reachable"


def _check(name: str, fn) -> dict:
    started = time.monotonic()
    try:
        detail = fn()
        return {"check": name, "ok": True, "seconds": round(time.monotonic() - started, 2), "detail": detail}
    except Exception as e:  # report every failure, never raise
        return {"check": name, "ok": False, "seconds": round(time.monotonic() - started, 2), "error": f"{type(e).__name__}: {e}"[:400]}


def run() -> dict:
    s = settings()
    checks = []

    def identity():
        import boto3

        creds = boto3.Session().get_credentials()  # no STS call: there is no sts endpoint in the VPC
        if creds is None:
            raise RuntimeError("no AWS credentials in the environment")
        return f"credentials from {creds.method}"

    def gateway_key_secret():
        if s.gateway_key:
            return "GATEWAY_API_KEY set directly"
        _client("secretsmanager").get_secret_value(SecretId=s.gateway_key_secret)  # same call (and permission) as startup
        return f"{s.gateway_key_secret} readable"

    def db_secret():
        from app import db

        if db.iam_auth():
            db.iam_token()
            return f"IAM auth token signed for {os.environ['DATABASE_USER']} (no password)"
        if os.environ.get("DATABASE_PASSWORD"):
            return "DATABASE_PASSWORD injected"
        _client("secretsmanager").get_secret_value(SecretId=os.environ["DATABASE_PASSWORD_SECRET_ARN"])
        return "password secret readable"

    def postgres():
        return _tcp(os.environ["DATABASE_HOST"], int(os.environ.get("DATABASE_PORT", "5432")))

    def litellm():
        url = f"{s.gateway_url.rstrip('/')}/health/liveliness"
        with urllib.request.urlopen(url, timeout=5) as r:
            return f"{url} -> HTTP {r.status}"

    def checkpoint_db():
        from app import db

        with db.pool(s.checkpoint_db, max_size=1).connection() as conn:
            return f"logged in to {s.checkpoint_db} as {conn.execute('SELECT current_user').fetchone()[0]}"

    def tools():
        if s.tool_backend == "gateway":
            host = urllib.parse.urlparse(s.mcp_gateway_url).hostname
            reach = _tcp(host, 443)
            from app.backends import GatewayBackend

            names = GatewayBackend(s.mcp_gateway_url, s.region).list_tools()
            return f"{reach}; tools: {names}"
        from app.backends import LambdaBackend

        backend = LambdaBackend(s.tools_function_prefix, client=_client("lambda"))
        out = backend.call("get_customer", {"customer_id": "C0001"})  # read-only
        if "customer_id" not in out:
            raise RuntimeError(f"unexpected answer: {str(out)[:200]}")
        docs = backend.call("search_docs", {"query": "refund policy", "k": 1})
        if "results" not in docs:
            raise RuntimeError(f"search_docs: {str(docs)[:200]}")
        return f"{backend.function_for('get_customer')} ok; search_docs returned {len(docs['results'])} passage(s)"

    for name, fn in [("aws credentials", identity), ("gateway key secret", gateway_key_secret), ("db credentials", db_secret),
                     ("postgres tcp", postgres), ("checkpoint db login", checkpoint_db), ("litellm gateway", litellm),
                     (f"tools ({s.tool_backend})", tools)]:
        checks.append(_check(name, fn))
    return {"hosting": s.hosting, "all_ok": all(c["ok"] for c in checks), "checks": checks}
