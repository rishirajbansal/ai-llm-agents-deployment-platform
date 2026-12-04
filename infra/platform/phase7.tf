################################################################################
# Phase 7: Observability, evaluation and reliability
#
#   traces ........ OTel in the API, agent and gateway -> ADOT collector sidecar -> X-Ray (xray VPC endpoint);
#                   tool Lambdas with active tracing join the agent's trace (botocore propagates the header)
#   ops dashboard . front door, agent, gateway, tools, data, with alarms that link to docs/runbooks
#   load test ..... k6 as a one-off Fargate task inside the VPC against the gateway (make loadtest)
#   evals ......... evals/agent: ~50 questions through API Gateway with expected answers (make evals)
################################################################################

# The collector image is mirrored from public ECR into this account (tasks have no internet route).
resource "aws_ecr_repository" "otel_collector" {
  name                 = "otel-collector-${var.environment}"
  image_tag_mutability = "IMMUTABLE" # version tags only
  force_delete         = local.force_delete

  image_scanning_configuration {
    scan_on_push = true
  }
}

locals {
  otel_collector_image       = var.enable_tracing && var.otel_collector_tag != "" ? "${aws_ecr_repository.otel_collector.repository_url}:${var.otel_collector_tag}" : null
  phase7_interface_endpoints = var.enable_tracing ? ["xray"] : []
}

################################################################################
# Ops dashboard and alarms
################################################################################

# Alarms that roll a deployment back while it runs (and through the blue/green bake time). By name: the alarms
# are created by module.observability, which itself reads the services' outputs, so a reference would be a cycle.
locals {
  ops_name   = "llm-ops-${var.environment}"
  blue_green = var.deployment_strategy == "BLUE_GREEN"
  deployment_alarms = {
    for k in ["api", "gateway", "agent"] : k => ["${local.ops_name}-${k}-5xx", "${local.ops_name}-${k}-unhealthy"]
  }
}

module "observability" {
  source = "../modules/observability"

  name        = local.ops_name
  kms_key_arn = module.security.kms_key_arn
  alarm_email = var.alarm_email

  services = merge(
    {
      api = {
        title                             = "API (Phase 1)"
        alb_arn_suffix                    = module.llm_service.alb_arn_suffix
        target_group_arn_suffix           = module.llm_service.target_group_arn_suffix
        blue_green                        = local.blue_green
        alternate_target_group_arn_suffix = module.llm_service.alternate_target_group_arn_suffix
        cluster_name                      = module.llm_service.cluster_name
        service_name                      = module.llm_service.service_name
        max_capacity                      = module.llm_service.max_capacity
        p95_latency_seconds               = 15
        runbook_errors                    = "llm-errors.md"
      }
      gateway = {
        title                             = "LiteLLM gateway"
        alb_arn_suffix                    = module.gateway.alb_arn_suffix
        target_group_arn_suffix           = module.gateway.target_group_arn_suffix
        blue_green                        = local.blue_green
        alternate_target_group_arn_suffix = module.gateway.alternate_target_group_arn_suffix
        cluster_name                      = module.gateway.cluster_name
        service_name                      = module.gateway.service_name
        max_capacity                      = module.gateway.max_capacity
        p95_latency_seconds               = 10 # one model call; measured p95 2-3 s on Gemma (Phase 6 benchmark)
        runbook_errors                    = "llm-errors.md"
      }
    },
    var.enable_agent ? {
      agent = {
        title                             = "Support agent (Fargate)"
        alb_arn_suffix                    = module.agent[0].alb_arn_suffix
        target_group_arn_suffix           = module.agent[0].target_group_arn_suffix
        blue_green                        = local.blue_green
        alternate_target_group_arn_suffix = module.agent[0].alternate_target_group_arn_suffix
        cluster_name                      = module.agent[0].cluster_name
        service_name                      = module.agent[0].service_name
        max_capacity                      = module.agent[0].max_capacity
        p95_latency_seconds               = 30 # a turn = several model calls + tools; API Gateway cuts off at 30 s
        runbook_errors                    = "agent-tools.md"
      }
    } : {},
  )

  gateway_log_group_name = module.gateway.log_group_name
  agent_log_group_name   = var.enable_agent ? module.agent[0].log_group_name : null
  monitor_agent          = var.enable_agent
  cost_namespace         = module.cost_dashboard.namespace
  cost_dashboard_name    = module.cost_dashboard.dashboard_name
  # Names built from plan-time values (same rule as the modules), so the alarm count is known before they exist.
  lambda_function_names = var.enable_agent ? concat(
    sort([for t in local.tool_names : "${local.mock_tools_name}-${replace(t, "_", "-")}"]), ["rag-ingest-${var.environment}"],
  ) : []
  rds_instance_id  = module.gateway_db.instance_id
  monitor_rds      = true # the database is part of every environment
  redis_cluster_id = "${module.gateway_redis.replication_group_id}-001"
  api_gateway_id   = module.api_edge.api_id
  waf_web_acl_name = module.waf.web_acl_name
}

################################################################################
# k6 load test (one-off Fargate task in the VPC; scripts/run_loadtest.sh)
################################################################################

module "loadtest" {
  source = "../modules/loadtest"

  name                       = "loadtest-${var.environment}"
  vpc_id                     = module.network.vpc_id
  endpoint_security_group_id = module.network.endpoint_security_group_id
  s3_prefix_list_id          = module.network.s3_prefix_list_id
  target_security_group_ids  = { gateway = module.gateway.alb_security_group_id }
  secrets                    = { LITELLM_MASTER_KEY = aws_secretsmanager_secret_version.litellm_master_key.secret_arn }
  image_tag                  = var.loadtest_image_tag
  kms_key_arn                = module.security.kms_key_arn
}
