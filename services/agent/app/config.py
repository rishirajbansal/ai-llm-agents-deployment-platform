"""Settings from environment variables. The same image runs on Fargate and on AgentCore Runtime;
only TOOL_BACKEND (and the endpoints it needs) differ between the two."""

from __future__ import annotations

import json
import os
from dataclasses import dataclass, field
from functools import lru_cache


def _env(name: str, default: str | None = None) -> str | None:
    value = os.environ.get(name, default)
    return value if value not in ("", None) else default


@dataclass(frozen=True)
class Settings:
    region: str = field(default_factory=lambda: _env("AWS_REGION", "us-east-1"))
    hosting: str = field(default_factory=lambda: _env("AGENT_HOSTING", "local"))  # fargate | agentcore | local

    # LLM: the LiteLLM gateway from Phase 2, called with the "support" tenant's virtual key
    gateway_url: str | None = field(default_factory=lambda: _env("GATEWAY_URL"))
    gateway_key: str | None = field(default_factory=lambda: _env("GATEWAY_API_KEY"))
    gateway_key_secret: str | None = field(default_factory=lambda: _env("GATEWAY_API_KEY_SECRET"))
    model: str = field(default_factory=lambda: _env("AGENT_MODEL", "agent"))
    max_steps: int = field(default_factory=lambda: int(_env("AGENT_MAX_STEPS", "12")))

    # Tools: "lambda" (invoke the mock-tools function directly) or "gateway" (MCP via AgentCore Gateway)
    tool_backend: str = field(default_factory=lambda: _env("TOOL_BACKEND", "lambda"))
    # One Lambda per tool (Phase 5): <prefix><tool name with "-">, e.g. tool-dev-get-customer
    tools_function_prefix: str | None = field(default_factory=lambda: _env("TOOLS_FUNCTION_PREFIX"))
    mcp_gateway_url: str | None = field(default_factory=lambda: _env("MCP_GATEWAY_URL"))

    # Checkpoints: "postgres" (durable; required for human approval across requests/instances) or "memory"
    checkpointer: str = field(default_factory=lambda: _env("CHECKPOINTER", "postgres"))
    checkpoint_db: str = field(default_factory=lambda: _env("CHECKPOINT_DB_NAME", "agent"))


def boto_config(read_timeout: int = 60):
    """Bounded timeouts: a blocked network path fails in seconds with a named error instead of hanging past
    the caller's timeout (boto3's default connect timeout is 60 s, x retries)."""
    from botocore.config import Config

    return Config(connect_timeout=5, read_timeout=read_timeout, retries={"max_attempts": 3, "mode": "standard"})


@lru_cache
def settings() -> Settings:
    return Settings()


def resolve_gateway_key(s: Settings) -> str:
    """The tenant key: from GATEWAY_API_KEY, or the Secrets Manager secret written by provision_tenants.py
    (value {"key": "sk-...", ...}). Read at startup by name, so Terraform needs no ARN for it."""
    if s.gateway_key:
        return s.gateway_key
    if not s.gateway_key_secret:
        raise RuntimeError("set GATEWAY_API_KEY or GATEWAY_API_KEY_SECRET")
    import boto3

    raw = boto3.client("secretsmanager", region_name=s.region, config=boto_config()).get_secret_value(SecretId=s.gateway_key_secret)["SecretString"]
    try:
        return json.loads(raw)["key"]
    except (ValueError, KeyError, TypeError):
        return raw.strip()
