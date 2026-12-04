"""Where the customer/order/ticket tools are executed.

LambdaBackend   Fargate path: lambda:InvokeFunction on the mock-tools function (through the lambda VPC endpoint).
GatewayBackend  AgentCore path: MCP tools/call on AgentCore Gateway, signed with SigV4 (AWS_IAM authorizer),
                through the bedrock-agentcore.gateway VPC endpoint. The Gateway invokes the same Lambda.

Both return the tool's JSON result as a dict, so the graph doesn't know which path it runs on.
"""

from __future__ import annotations

import itertools
import json
import logging
from typing import Protocol

import httpx

from app import tracing

log = logging.getLogger(__name__)

TOOL_NAMES = ("search_docs", "get_customer", "get_orders", "get_tickets", "create_ticket")


class ToolBackendError(RuntimeError):
    pass


class ToolBackend(Protocol):
    name: str

    def call(self, tool: str, arguments: dict) -> dict: ...


def _clean(arguments: dict) -> dict:
    return {k: v for k, v in arguments.items() if v is not None}


class LambdaBackend:
    """One function per tool: <prefix><tool-name>; each has its own least-privilege role."""

    name = "lambda"

    def __init__(self, function_prefix: str, client=None, region: str | None = None):
        if client is None:
            import boto3

            from app.config import boto_config

            client = boto3.client("lambda", region_name=region, config=boto_config())
        self.client = client
        self.function_prefix = function_prefix

    def function_for(self, tool: str) -> str:
        if tool not in TOOL_NAMES:
            raise ToolBackendError(f"unknown tool {tool}")
        return f"{self.function_prefix}{tool.replace('_', '-')}"

    def call(self, tool: str, arguments: dict) -> dict:
        with tracing.span("tool.call", {"tool.name": tool, "tool.backend": self.name}):
            return self._call(tool, arguments)

    def _call(self, tool: str, arguments: dict) -> dict:
        resp = self.client.invoke(
            FunctionName=self.function_for(tool),
            InvocationType="RequestResponse",
            Payload=json.dumps({"tool": tool, "arguments": _clean(arguments)}).encode(),
        )
        payload = json.loads(resp["Payload"].read() or b"{}")
        if resp.get("FunctionError"):
            raise ToolBackendError(f"{tool} failed in Lambda: {payload.get('errorMessage', payload)}")
        return payload


class SigV4Auth(httpx.Auth):
    """Signs each request with the task's IAM credentials (service name: bedrock-agentcore)."""

    requires_request_body = True

    def __init__(self, region: str, service: str = "bedrock-agentcore", session=None):
        import boto3

        self.session = session or boto3.Session()
        self.region = region
        self.service = service

    def auth_flow(self, request: httpx.Request):
        from botocore.auth import SigV4Auth as BotoSigV4
        from botocore.awsrequest import AWSRequest

        headers = {k: v for k, v in request.headers.items() if k.lower() in ("content-type", "accept", "mcp-session-id", "mcp-protocol-version")}
        aws_req = AWSRequest(method=request.method, url=str(request.url), data=request.content, headers=headers)
        BotoSigV4(self.session.get_credentials().get_frozen_credentials(), self.service, self.region).add_auth(aws_req)
        for k, v in aws_req.headers.items():
            request.headers[k] = v
        yield request


class GatewayBackend:
    """Minimal MCP (streamable HTTP) client: initialize once, tools/list once, then tools/call.

    Gateway tool names are "<target>___<tool>"; they are mapped back to the bare names the graph uses.
    """

    name = "gateway"
    PROTOCOL_VERSION = "2025-06-18"

    def __init__(self, url: str, region: str, http: httpx.Client | None = None, auth: httpx.Auth | None = None):
        self.url = url
        self.http = http or httpx.Client(timeout=httpx.Timeout(60.0, connect=10.0))
        self.auth = auth if auth is not None else SigV4Auth(region)
        self._ids = itertools.count(1)
        self._session_id: str | None = None
        self._names: dict[str, str] | None = None
        # Version the gateway agreed to in initialize. It must be sent on every later request: the gateway
        # rejects a version outside its supportedVersions with HTTP 400 (-32022).
        self.protocol_version = self.PROTOCOL_VERSION

    def _rpc(self, method: str, params: dict | None = None, notify: bool = False) -> dict:
        body: dict = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            body["params"] = params
        if not notify:
            body["id"] = next(self._ids)
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream", "MCP-Protocol-Version": self.protocol_version}
        if self._session_id:
            headers["Mcp-Session-Id"] = self._session_id
        resp = self.http.post(self.url, content=json.dumps(body).encode(), headers=headers, auth=self.auth)
        if resp.status_code in (401, 403):
            raise ToolBackendError(f"gateway denied {method}: HTTP {resp.status_code} {resp.text[:200]} (needs bedrock-agentcore:InvokeGateway)")
        if resp.status_code >= 400:
            raise ToolBackendError(f"gateway {method}: HTTP {resp.status_code} {resp.text[:300]}")
        self._session_id = resp.headers.get("mcp-session-id", self._session_id)
        if notify:
            return {}
        msg = self._parse(resp)
        if "error" in msg:
            raise ToolBackendError(f"gateway {method} error: {msg['error']}")
        return msg.get("result", {})

    @staticmethod
    def _parse(resp: httpx.Response) -> dict:
        if resp.headers.get("content-type", "").startswith("text/event-stream"):
            last = {}
            for line in resp.text.splitlines():
                if line.startswith("data:") and line[5:].strip():
                    data = json.loads(line[5:].strip())
                    if "result" in data or "error" in data:
                        last = data
            return last
        return resp.json()

    def _ensure_session(self) -> dict[str, str]:
        if self._names is None:
            init = self._rpc("initialize", {"protocolVersion": self.PROTOCOL_VERSION, "capabilities": {}, "clientInfo": {"name": "support-agent", "version": "1.0"}})
            self.protocol_version = init.get("protocolVersion") or self.protocol_version
            log.info("gateway MCP protocol version: %s", self.protocol_version)
            self._rpc("notifications/initialized", notify=True)
            tools = self._rpc("tools/list").get("tools", [])
            self._names = {t["name"].split("___", 1)[-1]: t["name"] for t in tools}
            log.info("gateway tools: %s", sorted(self._names.values()))
        return self._names

    def list_tools(self) -> list[str]:
        return sorted(self._ensure_session().values())

    def call(self, tool: str, arguments: dict) -> dict:
        with tracing.span("tool.call", {"tool.name": tool, "tool.backend": self.name}):
            return self._call(tool, arguments)

    def _call(self, tool: str, arguments: dict) -> dict:
        names = self._ensure_session()
        if tool not in names:
            raise ToolBackendError(f"tool {tool} is not exposed by the gateway (has: {sorted(names)})")
        result = self._rpc("tools/call", {"name": names[tool], "arguments": _clean(arguments)})
        if result.get("isError"):
            raise ToolBackendError(f"{tool} failed behind the gateway: {result.get('content')}")
        if isinstance(result.get("structuredContent"), dict):
            return result["structuredContent"]
        text = "".join(c.get("text", "") for c in result.get("content", []) if c.get("type") == "text")
        try:
            return json.loads(text)
        except ValueError:
            return {"result": text}


def build_backend(s) -> ToolBackend:
    if s.tool_backend == "gateway":
        if not s.mcp_gateway_url:
            raise RuntimeError("TOOL_BACKEND=gateway needs MCP_GATEWAY_URL")
        return GatewayBackend(s.mcp_gateway_url, s.region)
    if s.tool_backend == "lambda":
        if not s.tools_function_prefix:
            raise RuntimeError("TOOL_BACKEND=lambda needs TOOLS_FUNCTION_PREFIX")
        return LambdaBackend(s.tools_function_prefix, region=s.region)
    raise RuntimeError(f"unknown TOOL_BACKEND {s.tool_backend!r}")
