################################################################################
# dev: the platform (infra/platform) at learning-environment size. Everything can be destroyed and
# re-created at once, the GPU tier is off unless enabled (and then sleeps outside working hours), and ECS Exec is
# on for debugging.
#
# Variables are grouped by the phase they switch (phase4.tf ... phase7.tf); outputs.tf re-exports the
# platform's outputs.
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
  default     = "dev"
}

variable "region" {
  description = "AWS region where your Bedrock model access is enabled."
  type        = string
  default     = "us-east-1"
}

variable "model_id" {
  description = "Bedrock model ID or inference profile ID, copied from the Bedrock console."
  type        = string
  default     = "google.gemma-3-12b-it"
}

variable "enable_gpu_inference" {
  description = "Run the self-hosted vLLM tier (LiteLLM alias \"private\"). Off by default: needs a G-instance vCPU quota of at least 4 (new accounts have 0), an ~11 GB image mirror and a model download, and adds about $200 a month."
  type        = bool
  default     = false
}

variable "image_tag" {
  description = "API image tag (recorded in images.auto.tfvars by make api-image, or the git SHA from CI)."
  type        = string
  default     = "latest"
}

variable "gateway_image_tag" {
  description = "LiteLLM gateway image tag (recorded by make gateway-image). Empty = use image_tag."
  type        = string
  default     = ""
}


module "platform" {
  source = "../../platform"

  environment = var.environment
  model_id    = var.model_id

  image_tag          = var.image_tag
  gateway_image_tag  = var.gateway_image_tag
  agent_image_tag    = var.agent_image_tag
  otel_collector_tag = var.otel_collector_tag
  loadtest_image_tag = var.loadtest_image_tag

  enable_gpu_inference = var.enable_gpu_inference
  enable_agent         = var.enable_agent
  enable_agentcore     = var.enable_agentcore
  enable_tracing       = var.enable_tracing
  agentcore_az_ids     = var.agentcore_az_ids

  create_guardduty_detector         = var.create_guardduty_detector
  manage_bedrock_invocation_logging = var.manage_bedrock_invocation_logging

  alarm_email          = var.alarm_email
  cost_alarm_topic_arn = var.cost_alarm_topic_arn

  # dev profile: the platform defaults (one small task per service, single-AZ db.t4g.micro and cache.t4g.micro,
  # short log retention), spelled out where prod differs.
  vpc_cidr       = "10.20.0.0/16"
  az_count       = 2
  protect_data   = false # destroy and re-create freely
  allow_ecs_exec = true

  deployment_strategy = "ROLLING" # one task replaced at a time; BLUE_GREEN works here too, to try it out
}
