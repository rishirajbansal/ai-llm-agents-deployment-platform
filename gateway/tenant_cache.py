"""LiteLLM pre-call hook: isolate the response cache per tenant (LiteLLM team).

Without it, two tenants sending a byte-identical request share one cache entry. That leaks timing
(tenant B can tell tenant A asked the same thing) and, if a cached answer was built on tenant A's
context, its content. The hook prefixes every cache key with the caller's team ID and ignores any
client-supplied cache namespace, so a tenant can never read another tenant's entries.

Loaded from config.yaml: litellm_settings.callbacks: tenant_cache.tenant_cache_namespace
"""

from __future__ import annotations

from litellm.integrations.custom_logger import CustomLogger


class TenantCacheNamespace(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data: dict, call_type):
        tenant = getattr(user_api_key_dict, "team_id", None) or "no-team"
        control = data.get("cache")
        if isinstance(control, dict):
            control.pop("namespace", None)  # clients may opt in/out of caching, not pick a namespace
        data.setdefault("metadata", {})["redis_namespace"] = f"tenant:{tenant}"
        return data


tenant_cache_namespace = TenantCacheNamespace()
