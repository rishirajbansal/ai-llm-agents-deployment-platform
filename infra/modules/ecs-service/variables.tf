variable "name" {
  description = "Name prefix for all resources (keep it short: ALB and target group names are limited to 32 characters)."
  type        = string

  validation {
    condition     = length(var.name) <= 24
    error_message = "name must be 24 characters or fewer."
  }
}

# ---------------------------------------------------------------------------
# Network (from the network module)
# ---------------------------------------------------------------------------

variable "vpc_id" {
  description = "VPC ID."
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnets for the internal ALB and the ECS tasks."
  type        = list(string)
}

variable "endpoint_security_group_id" {
  description = "Security group of the interface VPC endpoints; the tasks are allowed to reach it on 443."
  type        = string
}

variable "s3_prefix_list_id" {
  description = "Prefix list of the S3 gateway endpoint, so tasks can pull ECR image layers from S3."
  type        = string
}

variable "allowed_client_cidrs" {
  description = "CIDRs allowed to call the internal ALB (e.g. the VPC CIDR, a peered VPC or a VPN range)."
  type        = list(string)
}

variable "allowed_client_security_groups" {
  description = "Security groups allowed to call the internal ALB, keyed by a static name (e.g. { api_gateway = sg-... } for an API Gateway VPC link). A map, so the keys are known at plan time even when the IDs aren't. Combine with allowed_client_cidrs = [] to accept nothing else."
  type        = map(string)
  default     = {}
}

variable "bedrock_access" {
  description = "Grant the task role bedrock:InvokeModel on the model ids. Set false for services that never call Bedrock directly."
  type        = bool
  default     = true
}

variable "log_kms_key_arn" {
  description = "KMS key for the CloudWatch log group (null = CloudWatch-managed encryption)."
  type        = string
  default     = null
}

variable "allow_internet_egress" {
  description = "Allow tasks to reach the internet on 443 (only useful with a NAT gateway, e.g. to call third-party APIs)."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# Model
# ---------------------------------------------------------------------------

variable "model_id" {
  description = <<-EOT
    Primary Bedrock model ID or cross-region inference profile ID, exactly as shown in the Bedrock console,
    passed to the app as MODEL_ID. Examples: "anthropic.claude-3-haiku-20240307-v1:0" (on-demand model ID) or
    "us.anthropic.claude-haiku-5-5" (inference profile). Model access must be enabled in the console.
    May be null when model_ids is set (e.g. for the LiteLLM gateway).
  EOT
  type        = string
  default     = null
}

variable "model_ids" {
  description = "More Bedrock model / inference profile IDs the task may invoke (IAM only), e.g. every model behind the gateway aliases."
  type        = list(string)
  default     = []
}

variable "additional_model_arns" {
  description = "Extra Bedrock model / inference profile ARNs the task may invoke (e.g. a fallback model)."
  type        = list(string)
  default     = []
}

variable "inject_app_environment" {
  description = "Pass MODEL_ID, SYSTEM_PROMPT, MAX_TOKENS, MAX_TOKENS_LIMIT and LOG_LEVEL (the services/api settings) to the container."
  type        = bool
  default     = true
}

variable "environment" {
  description = "Extra plain environment variables for the container (no secrets here: use var.secrets)."
  type        = map(string)
  default     = {}
}

variable "system_prompt" {
  description = "Optional system prompt passed to the app."
  type        = string
  default     = ""
}

variable "max_tokens" {
  description = "Default max output tokens."
  type        = number
  default     = 1024
}

variable "max_tokens_limit" {
  description = "Hard cap on max output tokens a caller may request (cost control)."
  type        = number
  default     = 4096
}

# ---------------------------------------------------------------------------
# Container / ECS
# ---------------------------------------------------------------------------

variable "container_image" {
  description = "Full image URI. Leave null to use the ECR repository created by this module with image_tag."
  type        = string
  default     = null
}

variable "image_tag" {
  description = "Image tag in the module's ECR repository (use a git SHA in CI)."
  type        = string
  default     = "latest"
}

variable "container_name" {
  description = "Container name in the task definition (also the log stream prefix)."
  type        = string
  default     = "api"
}

variable "container_port" {
  description = "Port the container listens on."
  type        = number
  default     = 8080
}

variable "container_command" {
  description = "Optional command override (Docker CMD) for the container."
  type        = list(string)
  default     = null
}

variable "health_check_path" {
  description = "HTTP path used by the ALB target group and the default container health check. Must not need auth."
  type        = string
  default     = "/health"
}

variable "container_health_check_command" {
  description = "Optional container health check command, e.g. [\"CMD-SHELL\", \"...\"]. Default: python urllib GET of health_check_path."
  type        = list(string)
  default     = null
}

variable "health_check_start_period" {
  description = "Seconds before failed container health checks count (raise for slow-starting images)."
  type        = number
  default     = 15
}

variable "health_check_grace_period" {
  description = "Seconds ECS ignores ALB health checks after a task starts."
  type        = number
  default     = 30
}

variable "readonly_root_filesystem" {
  description = "Mount the container root filesystem read-only (only applied when ECS Exec is off). /tmp stays writable."
  type        = bool
  default     = true
}

variable "cpu_architecture" {
  description = "X86_64 or ARM64 (Graviton, ~20% cheaper; build the image with --platform linux/arm64)."
  type        = string
  default     = "X86_64"

  validation {
    condition     = contains(["X86_64", "ARM64"], var.cpu_architecture)
    error_message = "cpu_architecture must be X86_64 or ARM64."
  }
}

variable "task_cpu" {
  description = "Fargate task CPU units (256 = 0.25 vCPU)."
  type        = number
  default     = 512
}

variable "task_memory" {
  description = "Fargate task memory (MiB)."
  type        = number
  default     = 1024
}

variable "desired_count" {
  description = "Initial number of tasks (autoscaling takes over afterwards)."
  type        = number
  default     = 2
}

variable "min_capacity" {
  description = "Autoscaling minimum tasks."
  type        = number
  default     = 2
}

variable "max_capacity" {
  description = "Autoscaling maximum tasks."
  type        = number
  default     = 6
}

variable "target_cpu_utilization" {
  description = "Target average CPU % for autoscaling."
  type        = number
  default     = 60
}

variable "target_requests_per_task" {
  description = "Target ALB requests per task per minute for autoscaling (LLM calls are I/O bound, so CPU alone lags)."
  type        = number
  default     = 120
}

variable "secrets" {
  description = "Map of environment variable name => Secrets Manager secret ARN injected into the container."
  type        = map(string)
  default     = {}
}

variable "additional_task_policies" {
  description = "Extra inline IAM policies (JSON) for the task role, keyed by a static policy name, e.g. { additional = data.aws_iam_policy_document.x.json }. A map, so the keys are known at plan time even when the JSON contains ARNs that only exist after apply."
  type        = map(string)
  default     = {}
}

variable "enable_execute_command" {
  description = "Enable ECS Exec for debugging (needs the 'ssmmessages' interface endpoint when there is no NAT)."
  type        = bool
  default     = true
}

variable "log_retention_days" {
  description = "CloudWatch log retention for the service."
  type        = number
  default     = 30
}

variable "log_level" {
  description = "App log level."
  type        = string
  default     = "INFO"
}

# ---------------------------------------------------------------------------
# Load balancer
# ---------------------------------------------------------------------------

variable "alb_idle_timeout" {
  description = "ALB idle timeout in seconds. Must exceed the longest pause between streamed chunks; the app keep-alive is set to 310s."
  type        = number
  default     = 300
}

variable "certificate_arn" {
  description = "Optional ACM certificate ARN. If set, the ALB listens on HTTPS 443 and redirects HTTP to HTTPS."
  type        = string
  default     = null
}

variable "deregistration_delay" {
  description = "Seconds the ALB keeps draining a stopping task, so in-flight streams can finish during deployments."
  type        = number
  default     = 120
}

variable "deletion_protection" {
  description = "Enable ALB deletion protection (turn on for production)."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# ECR
# ---------------------------------------------------------------------------

variable "ecr_force_delete" {
  description = "Allow terraform destroy to delete the ECR repository even if it contains images (handy for learning)."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}

################################################################################
# Tracing (Phase 7)
################################################################################

variable "otel_collector_image" {
  description = "ADOT collector image (in this account's ECR: make otel-image). Set to add a collector sidecar that receives OTLP on 127.0.0.1:4317/4318 and sends traces to X-Ray; the app container gets OTEL_EXPORTER_OTLP_ENDPOINT. null = no tracing."
  type        = string
  default     = null
}

variable "otel_indexed_attributes" {
  description = "Span attributes the collector turns into X-Ray annotations (searchable: annotation.agent_status = \"blocked\")."
  type        = list(string)
  default = [
    "agent.status", "agent.caller", "agent.resume", "tool.name", "tool.backend",
    "gen_ai.request.model", "gen_ai.response.model", "http.response.status_code",
  ]
}

variable "scale_out_cooldown" {
  description = "Seconds after a scale-out before another scale-out (target tracking)."
  type        = number
  default     = 60
}

variable "scale_in_cooldown" {
  description = "Seconds after a scale-in before another scale-in (target tracking). Long, so a short lull doesn't drop capacity."
  type        = number
  default     = 300
}


# --- Phase 8: release strategy -------------------------------------------------------------------------------

variable "deployment_strategy" {
  description = <<-EOT
    ROLLING: new tasks replace old ones behind the same target group (dev).
    BLUE_GREEN: ECS starts the new revision behind a second ("green") target group, shifts the production
    listener rule to it in one step, keeps the old revision for bake_time_minutes and rolls back if a
    deployment alarm fires meanwhile (prod).
  EOT
  type        = string
  default     = "ROLLING"

  validation {
    condition     = contains(["ROLLING", "BLUE_GREEN"], var.deployment_strategy)
    error_message = "ROLLING or BLUE_GREEN."
  }
}

variable "bake_time_minutes" {
  description = "BLUE_GREEN: minutes the old revision stays ready for an instant rollback after traffic moved."
  type        = number
  default     = 10
}

variable "deployment_alarm_names" {
  description = "CloudWatch alarms that roll a deployment back when they fire during it (both strategies). Names, not ARNs, so the alarms can live in another module."
  type        = list(string)
  default     = []
}
