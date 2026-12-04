"""tenant_cache.py hook, with a stub for litellm so the test needs no LiteLLM install."""

import asyncio
import sys
import types
from types import SimpleNamespace

stub = types.ModuleType("litellm.integrations.custom_logger")
stub.CustomLogger = object
sys.modules.setdefault("litellm", types.ModuleType("litellm"))
sys.modules.setdefault("litellm.integrations", types.ModuleType("litellm.integrations"))
sys.modules["litellm.integrations.custom_logger"] = stub

import tenant_cache  # noqa: E402


def run(team_id, data):
    return asyncio.run(tenant_cache.tenant_cache_namespace.async_pre_call_hook(
        SimpleNamespace(team_id=team_id), None, data, "acompletion"))


def test_namespace_is_the_callers_team():
    assert run("acme", {"model": "fast"})["metadata"]["redis_namespace"] == "tenant:acme"


def test_client_cannot_choose_another_tenants_namespace():
    out = run("acme", {"cache": {"use-cache": True, "namespace": "tenant:globex"}, "metadata": {"x": 1}})
    assert out["cache"] == {"use-cache": True}
    assert out["metadata"] == {"x": 1, "redis_namespace": "tenant:acme"}


def test_keys_without_team_share_one_namespace():
    assert run(None, {})["metadata"]["redis_namespace"] == "tenant:no-team"
