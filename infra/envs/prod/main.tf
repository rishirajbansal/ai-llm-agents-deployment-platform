################################################################################
# prod: the same platform as dev (infra/platform), sized and protected for production:
#   - 2+ tasks per service across 3 AZs, Multi-AZ Postgres, Redis with a replica and automatic failover
#   - deletion protection, final DB snapshot, 30-day recovery windows, no force-delete of images or data
#   - no ECS Exec, 90-day logs, 1-year audit logs
#   - images only by immutable tag (the git SHA from CI), never "latest"
#
# Deployed by CI (.github/workflows), not by hand: dev first, then the eval gate, then an approval.
################################################################################

terraform {
  required_version = ">= 1.10.0" # S3 backend with use_lockfile (S3-native state locking)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0, < 7.0" # a new major version is a deliberate upgrade, not a surprise in CI
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.5.0, < 4.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = ">= 2.4, < 3.0"
    }
    http = {
      source  = "hashicorp/http"
      version = ">= 3.4, < 4.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = "ai-llm-agents-deployment-platform"
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}

variable "environment" {
  description = "Environment name."
  type        = string
  default     = "prod"
}

variable "region" {
  description = "AWS region where your Bedrock model access is enabled."
  type        = string
  default     = "us-east-1"
}

variable "model_id" {
  description = "Bedrock model ID or inference profile ID of the Phase 1 API, copied from the Bedrock console."
  type        = string
  default     = "google.gemma-3-12b-it"
}

variable "enable_gpu_inference" {
  description = "Run the self-hosted vLLM tier (LiteLLM alias \"private\") around the clock on 2 GPU instances."
  type        = bool
  default     = false
}

variable "image_tag" {
  description = "Immutable image tag (git SHA from CI) of the API, and of the gateway and agent unless they set their own. Never 'latest'."
  type        = string

  validation {
    condition     = var.image_tag != "" && var.image_tag != "latest"
    error_message = "prod runs immutable tags only (the git SHA CI pushed), not \"latest\"."
  }
}

variable "gateway_image_tag" {
  description = "LiteLLM gateway image tag. Empty = image_tag."
  type        = string
  default     = ""
}


variable "gateway_extra_client_cidrs" {
  description = "CIDRs besides the VPC that may call the LiteLLM gateway's internal ALB (VPN, peered VPCs)."
  type        = list(string)
  default     = []
}

module "platform" {
  source = "../../platform"

  environment = var.environment
  model_id    = var.model_id

  image_tag          = var.image_tag
  gateway_image_tag  = var.gateway_image_tag
  agent_image_tag    = coalesce(var.agent_image_tag, var.image_tag)
  otel_collector_tag = var.otel_collector_tag
  loadtest_image_tag = coalesce(var.loadtest_image_tag, var.image_tag)

  enable_gpu_inference = var.enable_gpu_inference
  enable_agent         = var.enable_agent
  enable_agentcore     = var.enable_agentcore
  enable_tracing       = var.enable_tracing
  agentcore_az_ids     = var.agentcore_az_ids

  create_guardduty_detector         = var.create_guardduty_detector
  manage_bedrock_invocation_logging = var.manage_bedrock_invocation_logging

  alarm_email          = var.alarm_email
  cost_alarm_topic_arn = var.cost_alarm_topic_arn

  # --- prod profile ---
  vpc_cidr                   = "10.30.0.0/16" # dev is 10.20.0.0/16: no overlap, so the two can be peered
  az_count                   = 3
  gateway_extra_client_cidrs = var.gateway_extra_client_cidrs

  api_service     = { task_cpu = 1024, task_memory = 2048, desired_count = 2, min_capacity = 2, max_capacity = 10 }
  gateway_service = { task_cpu = 1024, task_memory = 2048, desired_count = 2, min_capacity = 2, max_capacity = 10 }
  agent_service   = { task_cpu = 1024, task_memory = 2048, desired_count = 2, min_capacity = 2, max_capacity = 6 }

  database = {
    instance_class               = "db.t4g.medium"
    multi_az                     = true
    backup_retention_days        = 14
    performance_insights_enabled = true
    apply_immediately            = false # instance changes wait for the maintenance window
  }
  redis = {
    node_type               = "cache.t4g.small"
    num_cache_clusters      = 2 # primary + replica, automatic failover, Multi-AZ
    snapshot_retention_days = 1
    apply_immediately       = false
  }
  gpu = {
    max_instances    = 2
    desired_count    = 2
    schedule_enabled = false # serve around the clock
  }

  # New revisions start behind a second target group; traffic moves in one step and the old revision stays ready
  # for 10 minutes. A 5xx or no-healthy-target alarm during the deployment or that bake time rolls it back.
  deployment_strategy = "BLUE_GREEN"
  bake_time_minutes   = 10

  protect_data   = true
  allow_ecs_exec = false # read-only root filesystems, nobody gets a shell next to production data
  log_retention_days = {
    services   = 90
    functions  = 90
    edge       = 90
    flow_logs  = 90
    audit_days = 365
  }
}
