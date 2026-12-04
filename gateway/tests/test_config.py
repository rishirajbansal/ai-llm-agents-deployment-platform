"""Static checks on gateway/config.yaml (no AWS, no LiteLLM install needed). Run: pytest gateway/tests"""

from pathlib import Path

import pytest
import yaml

CONFIG = yaml.safe_load((Path(__file__).resolve().parents[1] / "config.yaml").read_text())
MODELS = CONFIG["model_list"]
NAMES = {m["model_name"] for m in MODELS}


def test_required_aliases_exist():
    assert {"fast", "smart", "private"} <= NAMES


@pytest.mark.parametrize("model", MODELS, ids=lambda m: m["model_name"])
def test_every_model_is_bedrock_or_in_vpc_vllm(model):
    params = model["litellm_params"]
    # Tasks have no internet route: only Bedrock (via the VPC endpoint) or the self-hosted vLLM tier.
    if params["model"].startswith("bedrock/"):
        # Terraform strips these prefixes to build the IAM policy.
        assert params["aws_region_name"] == "os.environ/AWS_REGION"
        assert "aws_access_key_id" not in params, "use the ECS task role, never static keys"
    else:
        assert params["model"].startswith("hosted_vllm/")
        assert params["api_base"] == "os.environ/VLLM_API_BASE"
        assert params["api_key"] == "os.environ/VLLM_API_KEY"
        # Unknown to LiteLLM's cost map: without a price (model_info), tenant budgets would never count this model.
        assert model["model_info"]["input_cost_per_token"] > 0 and model["model_info"]["output_cost_per_token"] > 0


def test_private_route_matches_gpu_module():
    private = next(m for m in MODELS if m["model_name"] == "private")
    tf = (Path(__file__).resolve().parents[2] / "infra" / "platform" / "main.tf").read_text()
    served = private["litellm_params"]["model"].split("/", 1)[1]
    assert f'served_model_name = "{served}"' in tf, "LiteLLM model name must equal vLLM --served-model-name"


@pytest.mark.parametrize("model", MODELS, ids=lambda m: m["model_name"])
def test_timeouts_fit_under_alb_idle_timeout(model):
    assert model["litellm_params"]["timeout"] < 300


def test_fallbacks_point_to_defined_models_on_other_versions():
    by_name = {m["model_name"]: m["litellm_params"]["model"] for m in MODELS}
    fallbacks = CONFIG["litellm_settings"]["fallbacks"]
    covered = set()
    for rule in fallbacks:
        for source, targets in rule.items():
            covered.add(source)
            for target in targets:
                assert target in by_name, f"{source} falls back to undefined {target}"
                assert by_name[target] != by_name[source], f"{source} falls back to the same model"
    assert {"fast", "smart", "private"} <= covered


def test_no_model_group_aliases_that_bypass_fallbacks():
    # Found when booting LiteLLM 1.111: requests to a model_group_alias name skip the fallbacks.
    assert not CONFIG.get("router_settings", {}).get("model_group_alias")


def test_master_key_comes_from_environment():
    assert CONFIG["general_settings"]["master_key"] == "os.environ/LITELLM_MASTER_KEY"
    assert "sk-" not in (Path(__file__).resolve().parents[1] / "config.yaml").read_text()


def test_cache_is_opt_in_redis_tls_and_tenant_isolated():
    settings = CONFIG["litellm_settings"]
    params = settings["cache_params"]
    assert settings["cache"] is True
    assert params["type"] == "redis" and params["ssl"] is True
    assert params["mode"] == "default_off", "caching must be opt-in per request"
    assert "tenant_cache.tenant_cache_namespace" in str(settings["callbacks"])
    assert (Path(__file__).resolve().parents[1] / "tenant_cache.py").exists()


def test_rate_limits_are_shared_across_tasks_and_db_fails_closed():
    general = CONFIG["general_settings"]
    assert general["coordination_redis"]["host"] == "os.environ/REDIS_HOST"
    assert general["coordination_redis"]["ssl"] is True
    assert general["allow_requests_on_db_unavailable"] is False
    assert "database_url" not in general, "built from DATABASE_* env vars by LiteLLM"


def test_dockerfile_ships_hook_and_tenant_tooling():
    dockerfile = (Path(__file__).resolve().parents[1] / "Dockerfile").read_text()
    for item in ("tenant_cache.py", "tenants/", "config.yaml", "smoke_test.py", "phase2_test.py", "phase3_test.py",
                 "cost_logger.py", "phase6_test.py", "benchmark/"):
        assert item in dockerfile


def test_guardrail_on_every_call():
    """Phase 5: the Bedrock guardrail runs before and after every model call and can't be skipped."""
    rails = CONFIG.get("guardrails") or []
    assert len(rails) == 1
    params = rails[0]["litellm_params"]
    assert params["guardrail"] == "bedrock" and params["default_on"] is True
    assert set(params["mode"]) == {"pre_call", "post_call"}
    assert params["mask_request_content"] and params["mask_response_content"]
    assert params["guardrailIdentifier"] == "os.environ/GUARDRAIL_ID"
    assert params["guardrailVersion"] == "os.environ/GUARDRAIL_VERSION", "pin a version, never DRAFT"


@pytest.mark.parametrize("model", MODELS, ids=lambda m: m["model_name"])
def test_every_deployment_has_a_price(model):
    """Phase 6: LiteLLM spend, tenant budgets and cost_logger.py need a per-token price for every deployment."""
    info = model.get("model_info", {})
    assert info.get("input_cost_per_token", 0) > 0 and info.get("output_cost_per_token", 0) > 0
    assert info["output_cost_per_token"] >= info["input_cost_per_token"]


def test_prices_match_the_cost_model():
    """gateway/config.yaml and evals/benchmark/pricing.json must use the same Bedrock prices."""
    import json
    pricing = json.loads((Path(__file__).resolve().parents[2] / "evals/benchmark/pricing.json").read_text())
    for model in MODELS:
        alias = model["model_name"]
        if alias in pricing["bedrock_per_million_tokens"]:
            p = pricing["bedrock_per_million_tokens"][alias]
            assert round(model["model_info"]["input_cost_per_token"] * 1e6, 4) == p["input"], alias
            assert round(model["model_info"]["output_cost_per_token"] * 1e6, 4) == p["output"], alias


def test_cost_logger_is_a_callback():
    assert "cost_logger.cost_logger" in str(CONFIG["litellm_settings"]["callbacks"])
    assert (Path(__file__).resolve().parents[1] / "cost_logger.py").exists()


def test_otel_callback_without_message_content():
    """Phase 7: spans go to the collector; Terraform keeps prompts and answers off the spans."""
    assert "otel" in CONFIG["litellm_settings"]["callbacks"]
    tf = (Path(__file__).resolve().parents[2] / "infra" / "platform" / "main.tf").read_text()
    assert 'OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT = "NO_CONTENT"' in tf
    assert 'OTEL_EXPORTER = "in_memory"' in tf, "no console span dump when the collector is off"

