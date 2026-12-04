################################################################################
# Phase 4: RAG and the agent
#
#   docs bucket --S3 event--> rag_ingestion Lambda --> Titan v2 --> pgvector (db "rag")
#   mock_tools Lambda (synthetic customers / orders, tickets in DynamoDB)
#   support agent (LangGraph), one ARM64 image, two hosts:
#     - agent:     ECS Fargate behind an internal ALB, tools via lambda:InvokeFunction
#     - agentcore: AgentCore Runtime, tools via AgentCore Gateway (MCP)
#   Both call the LLM through the Phase 2 LiteLLM gateway (alias "agent", tenant "support") and keep
#   LangGraph checkpoints in Postgres (db "agent"), so a paused approval survives restarts.
################################################################################

locals {
  embedding_model_id     = "amazon.titan-embed-text-v2:0"
  embedding_dimensions   = 1024
  agent_key_secret_name  = "${local.tenant_secret_prefix}support/support-agent" # written by gateway/tenants/provision_tenants.py
  agent_gateway_alb_port = 80                                                   # LiteLLM ALB listener: HTTP inside the VPC
  enable_agentcore       = var.enable_agent && var.enable_agentcore
  phase4_interface_endpoints = concat(
    var.enable_agent ? ["lambda"] : [],                          # Fargate agent -> mock-tools Lambda
    local.enable_agentcore ? ["bedrock-agentcore.gateway"] : [], # AgentCore Runtime -> AgentCore Gateway (MCP)
  )

  phase4_database = {
    host                = module.gateway_db.address
    port                = module.gateway_db.port
    user                = module.gateway_db.username                                       # master: bootstrap function only
    password_secret_arn = aws_secretsmanager_secret_version.gateway_db_password.secret_arn # master: bootstrap function only
    security_group_id   = module.gateway_db.security_group_id
    resource_id         = module.gateway_db.resource_id # rds-db:connect ARNs (IAM database auth)
  }

  # Clients allowed into the RDS security group (merged into module.gateway_db in main.tf)
  phase4_db_clients = merge(
    var.enable_agent ? {
      agent       = module.agent[0].task_security_group_id
      ingestion   = module.rag_ingestion[0].security_group_id
      search_docs = module.mock_tools[0].search_security_group_id
    } : {},
    local.enable_agentcore ? { agentcore = module.agentcore[0].runtime_security_group_id } : {},
  )
}

################################################################################
# RAG ingestion
################################################################################

module "rag_ingestion" {
  source = "../modules/rag-ingestion"
  count  = var.enable_agent ? 1 : 0

  name                       = "rag-ingest-${var.environment}"
  package_path               = "${local.build_dir}/ingestion.zip"
  vpc_id                     = module.network.vpc_id
  subnet_ids                 = module.network.private_subnet_ids
  endpoint_security_group_id = module.network.endpoint_security_group_id
  s3_prefix_list_id          = module.network.s3_prefix_list_id
  database                   = local.phase4_database
  embedding_model_id         = local.embedding_model_id
  embedding_dimensions       = local.embedding_dimensions
  kms_key_arn                = module.security.kms_key_arn
  master_iam_auth            = true               # LiteLLM signs in with IAM tokens (gateway/db_auth.py): keep the master user in rds_iam
  force_destroy_bucket       = local.force_delete # dev: destroy even with documents inside
  log_retention_days         = var.log_retention_days.functions
}

################################################################################
# Mock tool APIs
################################################################################

module "mock_tools" {
  source = "../modules/mock-tools"
  count  = var.enable_agent ? 1 : 0

  name                 = local.mock_tools_name
  source_dir           = "${local.repo_root}/services/mock-tools"
  package_path         = "${local.build_dir}/tools.zip"
  kms_key_arn          = module.security.kms_key_arn
  embedding_model_id   = local.embedding_model_id
  embedding_dimensions = local.embedding_dimensions
  log_retention_days   = var.log_retention_days.functions

  search = {
    vpc_id                     = module.network.vpc_id
    subnet_ids                 = module.network.private_subnet_ids
    endpoint_security_group_id = module.network.endpoint_security_group_id
    db_host                    = module.gateway_db.address
    db_port                    = module.gateway_db.port
    db_security_group_id       = module.gateway_db.security_group_id
    db_resource_id             = module.gateway_db.resource_id
  }
}

################################################################################
# Agent on Fargate
################################################################################

# Built from plan-time values only (not module.mock_tools outputs): the ecs-service module decides whether to
# attach this policy with count = (json != null), and count can't depend on attributes known only after apply.
locals {
  mock_tools_name = "mock-tools-${var.environment}"
  tool_names      = ["search_docs", "get_customer", "get_orders", "get_tickets", "create_ticket"]
  # One function per tool (Phase 5): <name>-<tool-name>
  mock_tools_arns = [for t in local.tool_names : "arn:${data.aws_partition.current.partition}:lambda:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:function:${local.mock_tools_name}-${replace(t, "_", "-")}"]
  agent_db_user   = "arn:${data.aws_partition.current.partition}:rds-db:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:dbuser:${module.gateway_db.resource_id}/agent_app"
}

data "aws_iam_policy_document" "agent_task" {
  count = var.enable_agent ? 1 : 0

  statement {
    sid       = "CallTools"
    actions   = ["lambda:InvokeFunction"]
    resources = local.mock_tools_arns
  }
  statement {
    sid       = "CheckpointDbLogin"
    actions   = ["rds-db:connect"] # IAM auth as agent_app: no database password in the task
    resources = [local.agent_db_user]
  }
  statement {
    sid       = "TenantKey"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:${data.aws_partition.current.partition}:secretsmanager:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:secret:${local.agent_key_secret_name}-*"]
  }
}

module "agent" {
  source = "../modules/ecs-service"
  count  = var.enable_agent ? 1 : 0

  name = "agent-${var.environment}"

  vpc_id                     = module.network.vpc_id
  private_subnet_ids         = module.network.private_subnet_ids
  endpoint_security_group_id = module.network.endpoint_security_group_id
  s3_prefix_list_id          = module.network.s3_prefix_list_id
  # Phase 5: only the API Gateway VPC link may call the agent's ALB.
  allowed_client_cidrs           = []
  allowed_client_security_groups = { api_gateway = module.api_edge.vpc_link_security_group_id }
  log_kms_key_arn                = module.security.kms_key_arn

  container_name         = "agent"
  container_port         = 8080
  image_tag              = var.agent_image_tag
  cpu_architecture       = "ARM64" # same image as AgentCore Runtime, which only runs ARM64
  inject_app_environment = false
  bedrock_access         = false                      # chat goes through LiteLLM, embeddings happen in the search_docs tool
  otel_collector_image   = local.otel_collector_image # Phase 7: turn, model and tool spans to X-Ray

  environment = {
    AGENT_HOSTING          = "fargate"
    LOG_LEVEL              = "INFO"
    GATEWAY_URL            = module.gateway.service_url
    GATEWAY_API_KEY_SECRET = local.agent_key_secret_name
    AGENT_MODEL            = "agent"
    TOOL_BACKEND           = "lambda"
    TOOLS_FUNCTION_PREFIX  = "${local.mock_tools_name}-"
    DATABASE_HOST          = module.gateway_db.address
    DATABASE_PORT          = tostring(module.gateway_db.port)
    DATABASE_USER          = "agent_app"
    DATABASE_IAM_AUTH      = "true"
    DATABASE_SSLMODE       = "require"
    CHECKPOINT_DB_NAME     = "agent"
    CHECKPOINTER           = "postgres"
    # Phase 5: callers sign in with Cognito; the agent verifies the ID token itself (keys passed in here).
    AUTH_MODE         = "jwt"
    TRUST_LOCALHOST   = tostring(var.allow_ecs_exec) # ECS Exec tests inside the task (127.0.0.1 only); off in prod
    COGNITO_ISSUER    = module.cognito.issuer
    COGNITO_CLIENT_ID = module.cognito.client_id
    COGNITO_JWKS      = data.http.cognito_jwks.response_body
  }
  # try(): `make tf-outputs` (a refresh-only apply) sees no instance of a data source that was never read, e.g.
  # after Phase 1 on a fresh environment; a real plan always reads it, so the placeholder is never applied.
  additional_task_policies = { additional = try(data.aws_iam_policy_document.agent_task[0].json, jsonencode({ Version = "2012-10-17", Statement = [] })) }

  health_check_path         = "/ping"
  health_check_start_period = 30
  health_check_grace_period = 60

  task_cpu      = var.agent_service.task_cpu
  task_memory   = var.agent_service.task_memory
  desired_count = var.agent_service.desired_count
  min_capacity  = var.agent_service.min_capacity
  max_capacity  = var.agent_service.max_capacity
  # Phase 7 autoscaling: a turn holds a request open for 5-20 s while the task mostly waits on the gateway,
  # so CPU says little. Scale on requests: 60/min per task keeps ~5-20 turns in flight per task. Scale in
  # slowly (10 min): turns are long and a scale-in mid-turn costs the user a retry.
  target_requests_per_task = 60
  scale_in_cooldown        = 600
  # An agent turn is several LLM + tool round trips: allow long requests on the ALB.
  alb_idle_timeout = 300

  enable_execute_command = var.allow_ecs_exec
  deletion_protection    = var.protect_data
  ecr_force_delete       = local.force_delete
  log_retention_days     = var.log_retention_days.services

  deployment_strategy    = var.deployment_strategy
  bake_time_minutes      = var.bake_time_minutes
  deployment_alarm_names = local.deployment_alarms["agent"]
}

resource "aws_vpc_security_group_egress_rule" "agent_to_db" {
  count = var.enable_agent ? 1 : 0

  security_group_id            = module.agent[0].task_security_group_id
  description                  = "PostgreSQL (LangGraph checkpoints, as agent_app)"
  ip_protocol                  = "tcp"
  from_port                    = module.gateway_db.port
  to_port                      = module.gateway_db.port
  referenced_security_group_id = module.gateway_db.security_group_id
}

resource "aws_vpc_security_group_egress_rule" "agent_to_llm_gateway" {
  count = var.enable_agent ? 1 : 0

  security_group_id            = module.agent[0].task_security_group_id
  description                  = "LiteLLM gateway ALB"
  ip_protocol                  = "tcp"
  from_port                    = local.agent_gateway_alb_port
  to_port                      = local.agent_gateway_alb_port
  referenced_security_group_id = module.gateway.alb_security_group_id
}

################################################################################
# Agent on AgentCore Runtime + tools on AgentCore Gateway
################################################################################

# Known at plan time (no lookup of the subnets themselves), so this works on a fresh account too.
data "aws_availability_zones" "agentcore" {
  state = "available"
}

locals {
  az_id_by_name = zipmap(data.aws_availability_zones.agentcore.names, data.aws_availability_zones.agentcore.zone_ids)
  # private_subnet_ids[i] is in azs[i] (network module)
  agentcore_subnet_ids = [
    for i, id in module.network.private_subnet_ids : id
    if contains(var.agentcore_az_ids, local.az_id_by_name[module.network.azs[i]])
  ]
}

# A clear "image not found" (repository + tag) when AgentCore would start an image that was never pushed.
# A check block, not a plain data source: a plain one is read on every refresh too (make tf-outputs), and
# failed every refresh of an environment where Phase 4 isn't deployed yet. Here a miss is a warning.
check "agent_image_pushed" {
  data "aws_ecr_image" "agent" {
    repository_name = "agent-${var.environment}"
    image_tag       = var.agent_image_tag
  }

  assert {
    condition     = !local.enable_agentcore || data.aws_ecr_image.agent.image_digest != ""
    error_message = "AgentCore needs agent-${var.environment}:${var.agent_image_tag} in ECR: run make agent-image ENV=${var.environment} (make deploy-phase-4 does it)."
  }
}

module "agentcore" {
  source = "../modules/agentcore"
  count  = local.enable_agentcore ? 1 : 0

  name               = "support-agent-${var.environment}"
  container_uri      = "${module.agent[0].ecr_repository_url}:${var.agent_image_tag}"
  ecr_repository_arn = module.agent[0].ecr_repository_arn

  vpc_id                     = module.network.vpc_id
  subnet_ids                 = local.agentcore_subnet_ids
  endpoint_security_group_id = module.network.endpoint_security_group_id
  s3_prefix_list_id          = module.network.s3_prefix_list_id

  llm_gateway = {
    url               = module.gateway.service_url
    security_group_id = module.gateway.alb_security_group_id
    port              = local.agent_gateway_alb_port
  }
  gateway_key_secret_name = local.agent_key_secret_name
  database = {
    host              = module.gateway_db.address
    port              = module.gateway_db.port
    security_group_id = module.gateway_db.security_group_id
    resource_id       = module.gateway_db.resource_id
  }
  tools_function_arns = module.mock_tools[0].function_arns
}
