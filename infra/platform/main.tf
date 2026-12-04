################################################################################
# Phases 1-3: network, API, LiteLLM gateway (+ Postgres, Redis), self-hosted vLLM
################################################################################

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  repo_root = "${path.module}/../.."
  # Lambda packages are built by make into the environment's own folder (infra/envs/<env>/.build).
  build_dir = "${path.root}/.build"

  # protect_data (prod) vs throw-away (dev)
  secret_recovery_days = var.protect_data ? 30 : 0
  force_delete         = !var.protect_data

  tenant_secret_prefix = "llm-${var.environment}/tenants/"
}

module "network" {
  source = "../modules/network"

  name                  = "llm-${var.environment}"
  vpc_cidr              = var.vpc_cidr
  az_count              = var.az_count
  create_public_subnets = false # internal ALBs only; the public front door is API Gateway (Phase 5)
  nat_gateway_mode      = "none"

  interface_endpoints = concat(
    [
      "bedrock-runtime",
      "ecr.api",
      "ecr.dkr",
      "logs",
      "monitoring",
      "secretsmanager",
      "ssmmessages", # ECS Exec, for debugging from inside a task
    ],
    var.enable_gpu_inference ? ["ecs", "ecs-agent", "ecs-telemetry"] : [], # EC2 container instances (GPU tier)
    local.phase4_interface_endpoints,                                      # Phase 4: lambda, bedrock-agentcore.gateway
    local.phase7_interface_endpoints,                                      # Phase 7: xray
  )

  flow_logs_retention_days = var.log_retention_days.flow_logs
}

module "llm_service" {
  source = "../modules/ecs-service"

  name = "llm-api-${var.environment}"

  vpc_id                     = module.network.vpc_id
  private_subnet_ids         = module.network.private_subnet_ids
  endpoint_security_group_id = module.network.endpoint_security_group_id
  s3_prefix_list_id          = module.network.s3_prefix_list_id
  # Phase 5: reachable only through API Gateway (Cognito JWT) via its VPC link.
  allowed_client_cidrs           = []
  allowed_client_security_groups = { api_gateway = module.api_edge.vpc_link_security_group_id }
  log_kms_key_arn                = module.security.kms_key_arn

  model_id      = var.model_id
  image_tag     = var.image_tag
  system_prompt = "You are a concise, helpful assistant."

  task_cpu      = var.api_service.task_cpu
  task_memory   = var.api_service.task_memory
  desired_count = var.api_service.desired_count
  min_capacity  = var.api_service.min_capacity
  max_capacity  = var.api_service.max_capacity

  otel_collector_image = local.otel_collector_image # Phase 7: traces to X-Ray

  enable_execute_command = var.allow_ecs_exec
  deletion_protection    = var.protect_data
  ecr_force_delete       = local.force_delete
  log_retention_days     = var.log_retention_days.services

  deployment_strategy    = var.deployment_strategy
  bake_time_minutes      = var.bake_time_minutes
  deployment_alarm_names = local.deployment_alarms["api"]
}

################################################################################
# LiteLLM gateway: one OpenAI-compatible endpoint with "fast" and "smart" aliases
################################################################################

locals {
  # gateway/config.yaml is the single source of truth: the task role may invoke exactly the Bedrock models it lists.
  gateway_config    = yamldecode(file("${local.repo_root}/gateway/config.yaml"))
  gateway_model_ids = distinct([for m in local.gateway_config.model_list : trimprefix(trimprefix(m.litellm_params.model, "bedrock/"), "converse/") if startswith(m.litellm_params.model, "bedrock/")])
}

# Master key for the proxy. LiteLLM requires the "sk-" prefix. The value is also stored in Terraform state,
# so keep state in an encrypted, access-controlled S3 bucket (infra/bootstrap).
resource "random_password" "litellm_master_key" {
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "litellm_master_key" {
  name_prefix             = "llm-${var.environment}/litellm-master-key-"
  description             = "LiteLLM gateway master key (admin). Issue virtual keys to apps once Postgres is added."
  recovery_window_in_days = local.secret_recovery_days
  kms_key_id              = module.security.kms_key_arn # Phase 5: customer-managed key
}

resource "aws_secretsmanager_secret_version" "litellm_master_key" {
  secret_id     = aws_secretsmanager_secret.litellm_master_key.id
  secret_string = "sk-${random_password.litellm_master_key.result}"
}

module "gateway" {
  source = "../modules/ecs-service"

  name = "llm-gw-${var.environment}"

  vpc_id                     = module.network.vpc_id
  private_subnet_ids         = module.network.private_subnet_ids
  endpoint_security_group_id = module.network.endpoint_security_group_id
  s3_prefix_list_id          = module.network.s3_prefix_list_id
  allowed_client_cidrs       = concat([module.network.vpc_cidr], var.gateway_extra_client_cidrs)

  # LiteLLM image (gateway/Dockerfile), not the FastAPI app
  container_name         = "litellm"
  container_port         = 4000
  image_tag              = coalesce(var.gateway_image_tag, var.image_tag)
  inject_app_environment = false
  model_ids              = local.gateway_model_ids
  otel_collector_image   = local.otel_collector_image # Phase 7: LiteLLM "otel" callback -> collector -> X-Ray

  environment = merge(
    {
      LITELLM_LOCAL_MODEL_COST_MAP = "True" # no internet route: don't download the cost map
      LITELLM_LOG                  = "INFO"
      DATABASE_HOST                = module.gateway_db.address
      DATABASE_PORT                = tostring(module.gateway_db.port)
      DATABASE_NAME                = module.gateway_db.database_name
      DATABASE_USER                = module.gateway_db.username
      DATABASE_SSLMODE             = "require" # TLS; rds.force_ssl rejects plain connections anyway
      REDIS_HOST                   = module.gateway_redis.primary_endpoint_address
      REDIS_PORT                   = tostring(module.gateway_redis.port)
      REDIS_SSL                    = "True"
      TENANT_SECRET_PREFIX         = local.tenant_secret_prefix                                                         # used by tenants/provision_tenants.py
      VLLM_API_BASE                = try("${module.gpu_inference[0].service_url}/v1", "http://gpu-disabled.invalid/v1") # "private" falls back to "fast"
      # Phase 5: Bedrock guardrail on every model call; new tenant keys encrypted with the platform key
      GUARDRAIL_ID          = module.guardrail.guardrail_id
      GUARDRAIL_VERSION     = module.guardrail.guardrail_version
      TENANT_SECRET_KMS_KEY = module.security.kms_key_arn
    },
    # Phase 7: LiteLLM's "otel" callback (config.yaml). Spans join the caller's trace (traceparent header);
    # prompts and answers are not put on spans. Without the collector sidecar, spans stay in memory.
    local.otel_collector_image != null ? {
      OTEL_EXPORTER                                      = "otlp_http"
      OTEL_ENDPOINT                                      = "http://127.0.0.1:4318/v1/traces"
      OTEL_EXPORTER_OTLP_ENDPOINT                        = "http://127.0.0.1:4318/v1/traces"
      OTEL_SERVICE_NAME                                  = "llm-gw-${var.environment}"
      OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT = "NO_CONTENT"
    } : { OTEL_EXPORTER = "in_memory" },
  )
  # Database sign-in is decided at every start by gateway/db_auth.py (the image's entrypoint): an RDS IAM token
  # when it works, otherwise the password, after which it grants rds_iam so the next start uses a token. The
  # password is only needed for that first start; once tokens work, db_auth.py hides it from LiteLLM.
  secrets = {
    LITELLM_MASTER_KEY = aws_secretsmanager_secret_version.litellm_master_key.secret_arn
    DATABASE_PASSWORD  = aws_secretsmanager_secret_version.gateway_db_password.secret_arn
    REDIS_PASSWORD     = aws_secretsmanager_secret_version.gateway_redis_auth.secret_arn
    VLLM_API_KEY       = aws_secretsmanager_secret_version.vllm_api_key.secret_arn
  }
  additional_task_policies = { additional = data.aws_iam_policy_document.gateway_tenant_secrets.json }
  log_kms_key_arn          = module.security.kms_key_arn

  # /health/liveliness needs no key; /health would call every model on each check.
  health_check_path              = "/health/liveliness"
  container_health_check_command = ["CMD", "python3", "-c", "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:4000/health/liveliness', timeout=3).status == 200 else 1)"]
  health_check_start_period      = 60 # LiteLLM takes longer to start than the API
  health_check_grace_period      = 90
  readonly_root_filesystem       = false # LiteLLM writes to its app directory at startup

  task_cpu                 = var.gateway_service.task_cpu
  task_memory              = var.gateway_service.task_memory
  desired_count            = var.gateway_service.desired_count
  min_capacity             = var.gateway_service.min_capacity
  max_capacity             = var.gateway_service.max_capacity
  target_requests_per_task = 300 # the proxy only forwards; most time is spent waiting on Bedrock (5 req/s per task)
  scale_out_cooldown       = 60  # Phase 7: add capacity within a minute or two of a ramp (check with make loadtest)
  scale_in_cooldown        = 300

  enable_execute_command = var.allow_ecs_exec
  deletion_protection    = var.protect_data
  ecr_force_delete       = local.force_delete
  log_retention_days     = var.log_retention_days.services

  deployment_strategy    = var.deployment_strategy
  bake_time_minutes      = var.bake_time_minutes
  deployment_alarm_names = local.deployment_alarms["gateway"]
}

################################################################################
# Gateway state: RDS Postgres (virtual keys, teams, budgets, spend) and
# ElastiCache Redis (response cache, shared rate-limit and spend counters)
################################################################################

resource "random_password" "gateway_db" {
  length  = 32
  special = false # LiteLLM URL-encodes the password, but plain alphanumerics avoid surprises in other clients
}

resource "aws_secretsmanager_secret" "gateway_db_password" {
  name_prefix             = "llm-${var.environment}/gateway-db-password-"
  description             = "Password of the LiteLLM Postgres user. Rotate with docs/runbooks/rotate-secrets.md."
  recovery_window_in_days = local.secret_recovery_days
  kms_key_id              = module.security.kms_key_arn # Phase 5: customer-managed key
}

resource "aws_secretsmanager_secret_version" "gateway_db_password" {
  secret_id     = aws_secretsmanager_secret.gateway_db_password.id
  secret_string = random_password.gateway_db.result
}

resource "random_password" "gateway_redis_auth" {
  length  = 48
  special = false # ElastiCache AUTH tokens can't contain @, " or /
}

resource "aws_secretsmanager_secret" "gateway_redis_auth" {
  name_prefix             = "llm-${var.environment}/gateway-redis-auth-"
  description             = "ElastiCache AUTH token for the LiteLLM gateway."
  recovery_window_in_days = local.secret_recovery_days
  kms_key_id              = module.security.kms_key_arn # Phase 5: customer-managed key
}

resource "aws_secretsmanager_secret_version" "gateway_redis_auth" {
  secret_id     = aws_secretsmanager_secret.gateway_redis_auth.id
  secret_string = random_password.gateway_redis_auth.result
}

module "gateway_db" {
  source = "../modules/postgres-pgvector"

  name                    = "llm-gw-${var.environment}"
  vpc_id                  = module.network.vpc_id
  subnet_ids              = module.network.private_subnet_ids
  allowed_security_groups = merge({ gateway = module.gateway.task_security_group_id }, local.phase4_db_clients) # + Phase 4 clients

  database_name = "litellm"
  username      = "litellm"
  password      = random_password.gateway_db.result

  instance_class               = var.database.instance_class
  multi_az                     = var.database.multi_az
  backup_retention_days        = var.database.backup_retention_days
  performance_insights_enabled = var.database.performance_insights_enabled
  apply_immediately            = var.database.apply_immediately
  deletion_protection          = var.protect_data
  skip_final_snapshot          = !var.protect_data
  kms_key_arn                  = module.security.kms_key_arn # customer-managed key (Phase 5 baseline), like the secrets
}

module "gateway_redis" {
  source = "../modules/redis"

  name                    = "llm-gw-${var.environment}"
  vpc_id                  = module.network.vpc_id
  subnet_ids              = module.network.private_subnet_ids
  allowed_security_groups = { gateway = module.gateway.task_security_group_id }
  auth_token              = random_password.gateway_redis_auth.result

  node_type               = var.redis.node_type
  num_cache_clusters      = var.redis.num_cache_clusters
  snapshot_retention_days = var.redis.snapshot_retention_days
  apply_immediately       = var.redis.apply_immediately
  log_retention_days      = var.log_retention_days.functions
  kms_key_arn             = module.security.kms_key_arn # customer-managed key, like the database and secrets
}

# The gateway tasks' security group only allows egress to the VPC endpoints; open the two data stores.
resource "aws_vpc_security_group_egress_rule" "gateway_to_db" {
  security_group_id            = module.gateway.task_security_group_id
  description                  = "PostgreSQL"
  ip_protocol                  = "tcp"
  from_port                    = module.gateway_db.port
  to_port                      = module.gateway_db.port
  referenced_security_group_id = module.gateway_db.security_group_id
}

resource "aws_vpc_security_group_egress_rule" "gateway_to_redis" {
  security_group_id            = module.gateway.task_security_group_id
  description                  = "ElastiCache"
  ip_protocol                  = "tcp"
  from_port                    = module.gateway_redis.port
  to_port                      = module.gateway_redis.port
  referenced_security_group_id = module.gateway_redis.security_group_id
}

# One-off gateway tasks (make gateway-tenants: tenants/provision_tenants.py) call the proxy through its own ALB.
resource "aws_vpc_security_group_egress_rule" "gateway_to_own_alb" {
  security_group_id            = module.gateway.task_security_group_id
  description                  = "One-off tasks (tenant provisioning) to the gateway ALB"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = module.gateway.alb_security_group_id
}

# tenants/provision_tenants.py runs inside a gateway task and stores each new virtual key in Secrets Manager
# (LiteLLM keeps only a hash). Write-only, and only under the tenants/ prefix.
data "aws_iam_policy_document" "gateway_tenant_secrets" {
  statement {
    sid = "StoreTenantKeys"
    actions = [
      "secretsmanager:CreateSecret",
      "secretsmanager:PutSecretValue",
      "secretsmanager:DescribeSecret",
    ]
    resources = ["arn:${data.aws_partition.current.partition}:secretsmanager:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:secret:${local.tenant_secret_prefix}*"]
  }
  statement {
    sid       = "ApplyGuardrail" # Phase 5: LiteLLM calls ApplyGuardrail before and after every model call
    actions   = ["bedrock:ApplyGuardrail"]
    resources = [module.guardrail.guardrail_arn]
  }
  statement {
    sid       = "GatewayDbIamLogin" # IAM token sign-in as the LiteLLM database user (gateway/db_auth.py)
    actions   = ["rds-db:connect"]
    resources = ["arn:${data.aws_partition.current.partition}:rds-db:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:dbuser:${module.gateway_db.resource_id}/${module.gateway_db.username}"]
  }
}

################################################################################
# Self-hosted model: vLLM on GPU instances (ECS on EC2), third LiteLLM route "private"
################################################################################

resource "random_password" "vllm_api_key" {
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "vllm_api_key" {
  name_prefix             = "llm-${var.environment}/vllm-api-key-"
  description             = "Bearer token vLLM requires; only the gateway has it."
  recovery_window_in_days = local.secret_recovery_days
  kms_key_id              = module.security.kms_key_arn # Phase 5: customer-managed key
}

resource "aws_secretsmanager_secret_version" "vllm_api_key" {
  secret_id     = aws_secretsmanager_secret.vllm_api_key.id
  secret_string = random_password.vllm_api_key.result
}

module "gpu_inference" {
  source = "../modules/gpu-inference"
  count  = var.enable_gpu_inference ? 1 : 0

  name                       = "llm-gpu-${var.environment}"
  vpc_id                     = module.network.vpc_id
  private_subnet_ids         = module.network.private_subnet_ids
  endpoint_security_group_id = module.network.endpoint_security_group_id
  s3_prefix_list_id          = module.network.s3_prefix_list_id
  allowed_security_groups    = { gateway = module.gateway.task_security_group_id }
  api_key_secret_arn         = aws_secretsmanager_secret_version.vllm_api_key.secret_arn

  served_model_name = "qwen3-8b"
  weights_prefix    = "models/qwen3-8b"
  instance_types    = ["g6.xlarge", "g5.xlarge"]
  max_model_len     = 8192

  use_spot           = var.gpu.use_spot
  max_instances      = var.gpu.max_instances
  desired_count      = var.gpu.desired_count
  ecr_force_delete   = local.force_delete
  log_retention_days = var.log_retention_days.functions

  schedule_enabled  = var.gpu.schedule_enabled
  schedule_timezone = var.gpu.schedule_timezone
  schedule_start    = var.gpu.schedule_start
  schedule_stop     = var.gpu.schedule_stop
  schedule_days     = var.gpu.schedule_days
}

resource "aws_vpc_security_group_egress_rule" "gateway_to_vllm" {
  count = var.enable_gpu_inference ? 1 : 0

  security_group_id            = module.gateway.task_security_group_id
  description                  = "vLLM internal ALB"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = module.gpu_inference[0].alb_security_group_id
}
