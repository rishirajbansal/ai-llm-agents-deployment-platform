"""cost_logger.py: one llm_cost line per call, with a stub for litellm so no LiteLLM install is needed."""

import asyncio
import io
import json
import sys
import types
from datetime import datetime, timedelta

stub = types.ModuleType("litellm.integrations.custom_logger")
stub.CustomLogger = object
sys.modules.setdefault("litellm", types.ModuleType("litellm"))
sys.modules.setdefault("litellm.integrations", types.ModuleType("litellm.integrations"))
sys.modules["litellm.integrations.custom_logger"] = stub

import cost_logger  # noqa: E402

T0 = datetime(2026, 12, 3, 12, 0, 0)


def kwargs(**slo_overrides):
    slo = {
        "id": "req-1", "model_group": "fast", "model_id": "fast-gemma-3-4b", "model": "google.gemma-3-4b-it",
        "prompt_tokens": 400, "completion_tokens": 100, "total_tokens": 500, "response_cost": 0.000024,
        "cache_hit": False, "startTime": T0, "endTime": T0 + timedelta(milliseconds=900),
        "completionStartTime": T0 + timedelta(milliseconds=300),
        "metadata": {"user_api_key_team_alias": "Acme Corp", "user_api_key_team_id": "acme", "user_api_key_alias": "acme-prod"},
    }
    slo.update(slo_overrides)
    return {"standard_logging_object": slo,
            "messages": [{"role": "system", "content": "x" * 5000}, {"role": "user", "content": "y" * 1500}]}


ANSWER = {"choices": [{"message": {"role": "assistant", "content": "z" * 800}}]}


def emit(kw, response=ANSWER, status="success", rate=0.0004):
    out = io.StringIO()
    logger = cost_logger.CostLogger(stream=out)
    logger.guardrail_rate = rate
    hook = logger.async_log_success_event if status == "success" else logger.async_log_failure_event
    asyncio.run(hook(kw, response, None, None))
    lines = [json.loads(line) for line in out.getvalue().splitlines()]
    return lines[0] if lines else None


def test_text_units_round_up_per_1000_characters():
    assert [cost_logger.text_units(n) for n in (0, 1, 1000, 1001, 2500)] == [0, 1, 1, 2, 3]


def test_success_line_has_tenant_tokens_and_costs():
    r = emit(kwargs())
    assert r["event"] == "llm_cost" and r["status"] == "success"
    assert (r["tenant"], r["tenant_name"], r["key_alias"]) == ("acme", "Acme Corp", "acme-prod")
    assert (r["model_group"], r["deployment"]) == ("fast", "fast-gemma-3-4b")
    assert (r["prompt_tokens"], r["completion_tokens"]) == (400, 100)
    # only the latest user message (1,500 chars = 2 units) and the answer (800 chars = 1 unit) are checked
    assert r["guardrail_text_units"] == 3
    assert r["guardrail_cost_usd"] == 0.0012
    assert r["total_cost_usd"] == round(0.000024 + 0.0012, 10)  # charge below the guardrail estimate: added on top
    assert (r["latency_ms"], r["ttft_ms"]) == (900, 300)
    assert r["cache_hit_n"] == 0 and r["error_n"] == 0


def test_guardrail_inside_the_litellm_charge_is_not_counted_twice():
    """Measured in dev: 35 + 2 tokens on Gemma 3 4B were charged $0.00080156 = tokens + 2 units x $0.0004."""
    kw = kwargs(response_cost=0.00080156, prompt_tokens=35, completion_tokens=2)
    kw["messages"] = [{"role": "user", "content": "y" * 80}]
    r = emit(kw, response={"choices": [{"message": {"content": "Red."}}]})
    assert r["guardrail_text_units"] == 2 and r["guardrail_cost_usd"] == 0.0008
    assert r["model_cost_usd"] == 0.00000156 and r["total_cost_usd"] == 0.00080156


def test_guardrail_added_when_litellm_does_not_include_it():
    out = io.StringIO()
    logger = cost_logger.CostLogger(stream=out)
    logger.guardrail_rate, logger.guardrail_included = 0.0004, False
    asyncio.run(logger.async_log_success_event(kwargs(response_cost=0.002), ANSWER, None, None))
    r = json.loads(out.getvalue())
    assert r["model_cost_usd"] == 0.002 and r["total_cost_usd"] == round(0.002 + 0.0012, 10)


def test_no_prompt_or_answer_text_is_logged():
    r = emit(kwargs())
    assert "y" * 50 not in json.dumps(r) and "z" * 50 not in json.dumps(r)


def test_cache_hit_has_no_model_cost_and_no_output_check():
    r = emit(kwargs(cache_hit=True, response_cost=0))
    assert r["cache_hit_n"] == 1 and r["model_cost_usd"] == 0 and r["guardrail_text_units"] == 2


def test_failure_counts_input_check_only():
    r = emit(kwargs(response_cost=None, error_information={"error_class": "RateLimitError"}), response=None, status="failure")
    assert r["status"] == "failure" and r["error_n"] == 1 and r["error_type"] == "RateLimitError"
    assert r["guardrail_text_units"] == 2 and r["model_cost_usd"] == 0


def test_key_without_team_is_no_team():
    r = emit(kwargs(metadata={}))
    assert r["tenant"] == "no-team"


def test_guardrail_cost_can_be_turned_off():
    assert emit(kwargs(), rate=0)["guardrail_cost_usd"] == 0


def test_intermediate_events_without_payload_are_skipped():
    assert emit({"messages": []}) is None


def test_errors_never_raise():
    r = emit({"standard_logging_object": {"prompt_tokens": "not-a-number"}})
    assert r["event"] == "llm_cost_error"
