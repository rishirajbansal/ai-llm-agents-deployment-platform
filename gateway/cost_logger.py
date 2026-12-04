"""LiteLLM callback: one JSON line per model call with tokens and cost, per tenant.

    {"event": "llm_cost", "tenant": "acme", "key_alias": "acme-prod", "model_group": "fast",
     "deployment": "fast-gemma-3-4b", "prompt_tokens": 412, "completion_tokens": 96, "model_cost_usd": 0.0000242,
     "guardrail_text_units": 2, "guardrail_cost_usd": 0.0008, "total_cost_usd": 0.0008242, "latency_ms": 931, ...}

CloudWatch Logs metric filters turn these lines into per-tenant and per-model metrics, and the cost dashboard
(infra/modules/cost-dashboard) charts them. LiteLLM's own spend tracking (Postgres, budgets) is unchanged; this
adds what it does not show:

  - the Bedrock Guardrails charge. Every call is checked twice (latest user message before, the answer after),
    billed per text unit of up to 1,000 characters for each paid policy (content filters, denied topics,
    sensitive information). For small models that is most of the cost of a call.
  - one queryable line per request, with tenant, key, deployment actually used (fallbacks), cache hit, latency.

Model token prices come from model_info in config.yaml (Bedrock list prices; an internal chargeback rate for
the self-hosted vLLM route). The guardrail price is GUARDRAIL_COST_PER_TEXT_UNIT (USD per text unit, all paid
policies together; 0 turns it off). LiteLLM already adds the guardrail to response_cost, so the line splits it
out (GUARDRAIL_COST_IN_RESPONSE_COST=false for a LiteLLM that doesn't). Prompts and answers are never logged.

Loaded from config.yaml: litellm_settings.callbacks: cost_logger.cost_logger
"""

from __future__ import annotations

import json
import math
import os
import sys
from datetime import datetime

from litellm.integrations.custom_logger import CustomLogger

TEXT_UNIT_CHARS = 1000
# content filters $0.15 + denied topics $0.15 + sensitive information $0.10 per 1,000 text units (us-east-1)
DEFAULT_GUARDRAIL_COST_PER_TEXT_UNIT = 0.0004


def text_units(chars: int) -> int:
    """Bedrock Guardrails bills text in units of up to 1,000 characters; any checked text is at least 1 unit."""
    return max(1, math.ceil(chars / TEXT_UNIT_CHARS)) if chars > 0 else 0


def _text(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):  # OpenAI content parts
        return "".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


def latest_user_chars(messages) -> int:
    """The guardrail checks only the latest user message before the call (experimental_use_latest_role_message_only)."""
    for m in reversed(messages or []):
        if isinstance(m, dict) and m.get("role") == "user":
            return len(_text(m.get("content")))
    return 0


def answer_chars(response_obj) -> int:
    try:
        choices = response_obj["choices"] if isinstance(response_obj, dict) else response_obj.choices
        total = 0
        for c in choices:
            msg = c["message"] if isinstance(c, dict) else c.message
            content = msg.get("content") if isinstance(msg, dict) else getattr(msg, "content", None)
            total += len(_text(content))
        return total
    except (AttributeError, KeyError, TypeError):
        return 0


def _ms(a, b):
    try:
        if isinstance(a, datetime) and isinstance(b, datetime):
            return round((b - a).total_seconds() * 1000)
        return round((float(b) - float(a)) * 1000)
    except (TypeError, ValueError):
        return None


def build_record(kwargs: dict, response_obj, status: str, guardrail_rate: float,
                 guardrail_included: bool = True) -> dict | None:
    slo = kwargs.get("standard_logging_object")
    if not isinstance(slo, dict):
        return None  # intermediate streaming events carry no payload
    meta = slo.get("metadata") or {}
    cache_hit = bool(slo.get("cache_hit"))
    charged = float(slo.get("response_cost") or 0.0)
    in_units = text_units(latest_user_chars(kwargs.get("messages")))
    out_units = text_units(answer_chars(response_obj)) if status == "success" and not cache_hit else 0
    units = in_units + out_units
    guardrail_cost = units * guardrail_rate
    # LiteLLM adds its Bedrock guardrail cost to response_cost (measured: 35 + 2 tokens on Gemma 3 4B were charged
    # $0.00080156 = $0.00000156 tokens + 2 text units x $0.0004). Split it out instead of counting it twice; when
    # the charge is smaller than the guardrail estimate (cache hit, failure, a LiteLLM without guardrail costing)
    # the charge is all model cost and the guardrail is added on top.
    if guardrail_included and charged >= guardrail_cost:
        model_cost = charged - guardrail_cost
    else:
        model_cost = charged
    start, end, first = slo.get("startTime"), slo.get("endTime"), slo.get("completionStartTime")
    record = {
        "event": "llm_cost",
        "request_id": slo.get("id"),
        "status": status,
        # tenant = LiteLLM team_id = the id in tenants/tenants.yaml (stable, used as the metric dimension)
        "tenant": meta.get("user_api_key_team_id") or "no-team",
        "tenant_name": meta.get("user_api_key_team_alias"),
        "key_alias": meta.get("user_api_key_alias"),
        "model_group": slo.get("model_group") or slo.get("model"),
        "deployment": slo.get("model_id"),
        "model": slo.get("model"),
        "prompt_tokens": int(slo.get("prompt_tokens") or 0),
        "completion_tokens": int(slo.get("completion_tokens") or 0),
        "total_tokens": int(slo.get("total_tokens") or 0),
        "cache_hit": cache_hit,
        "cache_hit_n": int(cache_hit),
        "error_n": int(status != "success"),
        "model_cost_usd": round(model_cost, 10),
        "guardrail_text_units": units,
        "guardrail_cost_usd": round(guardrail_cost, 10),
        "total_cost_usd": round(model_cost + guardrail_cost, 10),
        "latency_ms": _ms(start, end),
        "ttft_ms": _ms(start, first) if first and first != end else None,
    }
    if status != "success":
        record["error_type"] = (slo.get("error_information") or {}).get("error_class") or "error"
    return record


class CostLogger(CustomLogger):
    def __init__(self, stream=None):
        self.stream = stream or sys.stdout
        try:
            self.guardrail_rate = float(os.environ.get("GUARDRAIL_COST_PER_TEXT_UNIT", DEFAULT_GUARDRAIL_COST_PER_TEXT_UNIT))
        except ValueError:
            self.guardrail_rate = DEFAULT_GUARDRAIL_COST_PER_TEXT_UNIT
        # "true": LiteLLM's response_cost already contains the guardrail charge (LiteLLM with Bedrock guardrail costing)
        self.guardrail_included = os.environ.get("GUARDRAIL_COST_IN_RESPONSE_COST", "true").lower() == "true"

    def _emit(self, kwargs, response_obj, status):
        try:
            record = build_record(kwargs, response_obj, status, self.guardrail_rate, self.guardrail_included)
            if record:
                self.stream.write(json.dumps(record, default=str) + "\n")
                self.stream.flush()
        except Exception as e:  # logging must never break a model call
            self.stream.write(json.dumps({"event": "llm_cost_error", "error": repr(e)[:200]}) + "\n")

    async def async_log_success_event(self, kwargs, response_obj, start_time, end_time):
        self._emit(kwargs, response_obj, "success")

    async def async_log_failure_event(self, kwargs, response_obj, start_time, end_time):
        self._emit(kwargs, response_obj, "failure")


cost_logger = CostLogger()
