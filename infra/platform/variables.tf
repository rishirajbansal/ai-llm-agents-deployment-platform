################################################################################
# What the environment chooses. Defaults are the dev values; infra/envs/prod overrides the sizes and
# protections. Everything an environment doesn't set behaves exactly as dev did before the platform module.
################################################################################

variable "environment" {
  description = "Environment name (dev, prod). Part of every resource name."
  type        = string
}

variable "model_id" {
  description = "Bedrock model ID or inference profile ID of the Phase 1 API, copied from the Bedrock console."
  type        = string
}

# --- Images (immutable tags, recorded by make or set by CI) ----------------------------------------------

variable "image_tag" {
  description = "API image tag."
  type        = string
}

variable "gateway_image_tag" {
  description = "LiteLLM gateway image tag. Empty = use image_tag."
  type        = string
  default     = ""
}

variable "agent_image_tag" {
  description = "Agent image tag (ARM64)."
  type        = string
  default     = "latest"
}

variable "otel_collector_tag" {
  description = "ADOT collector image tag in the otel-collector ECR repo. Empty = no sidecar yet."
  type        = string
  default     = ""
}

variable "loadtest_image_tag" {
  description = "k6 image tag."
  type        = string
  default     = "latest"
}

# --- Features (one per phase that can be switched off) -----------------------------------------------------

variable "enable_gpu_inference" {
  description = "Phase 3: self-hosted vLLM tier (LiteLLM alias \"private\"). Needs a G-instance vCPU quota of at least 4."
  type        = bool
  default     = false
}

variable "enable_agent" {
  description = "Phase 4: ingestion, mock tools and the agent on Fargate."
  type        = bool
  default     = true
}

variable "enable_agentcore" {
  description = "Phase 4: the same agent on AgentCore Runtime with tools behind AgentCore Gateway (needs enable_agent)."
  type        = bool
  default     = true
}

variable "enable_tracing" {
  description = "Phase 7: ADOT collector sidecar in the API, gateway and agent tasks, traces to X-Ray."
  type        = bool
  default     = true
}


variable "agentcore_az_ids" {
  description = "AZ IDs where AgentCore Runtime can place VPC ENIs. Private subnets outside them are skipped."
  type        = list(string)
  default     = ["use1-az1", "use1-az2", "use1-az4"]
}

# --- Account-wide settings (one per account + region) -------------------------------------------------------

variable "create_guardduty_detector" {
  description = "Create the GuardDuty detector. false when the account/region already has one (e.g. dev and prod in one account)."
  type        = bool
  default     = true
}

variable "manage_bedrock_invocation_logging" {
  description = "Own the account's Bedrock model invocation logging setting (one per account + region). false in the second environment of a shared account."
  type        = bool
  default     = true
}

# --- Alerts ------------------------------------------------------------------------------------------------

variable "alarm_email" {
  description = "E-mail subscribed to the ops alarm topic. null = no subscription."
  type        = string
  default     = null
}

variable "cost_alarm_topic_arn" {
  description = "SNS topic for the tenant daily cost alarms. null = alarms only in the console."
  type        = string
  default     = null
}

# --- Network ---------------------------------------------------------------------------------------------

variable "vpc_cidr" {
  description = "VPC CIDR. Give each environment its own range so they can be peered later."
  type        = string
  default     = "10.20.0.0/16"
}

variable "az_count" {
  description = "Availability zones (private subnets) to spread tasks, the database and Redis over."
  type        = number
  default     = 2
}

variable "gateway_extra_client_cidrs" {
  description = "CIDRs besides the VPC that may call the LiteLLM gateway's internal ALB (VPN, peered VPCs)."
  type        = list(string)
  default     = []
}

# --- Sizes -----------------------------------------------------------------------------------------------

variable "api_service" {
  description = "Phase 1 API on Fargate."
  type = object({
    task_cpu      = optional(number, 512)
    task_memory   = optional(number, 1024)
    desired_count = optional(number, 1)
    min_capacity  = optional(number, 1)
    max_capacity  = optional(number, 4)
  })
  default = {}
}

variable "gateway_service" {
  description = "LiteLLM gateway on Fargate."
  type = object({
    task_cpu      = optional(number, 1024)
    task_memory   = optional(number, 2048)
    desired_count = optional(number, 1)
    min_capacity  = optional(number, 1)
    max_capacity  = optional(number, 3)
  })
  default = {}
}

variable "agent_service" {
  description = "Support agent on Fargate (ARM64)."
  type = object({
    task_cpu      = optional(number, 512)
    task_memory   = optional(number, 1024)
    desired_count = optional(number, 1)
    min_capacity  = optional(number, 1)
    max_capacity  = optional(number, 3)
  })
  default = {}
}

variable "database" {
  description = "RDS Postgres (LiteLLM keys and spend, pgvector, agent checkpoints)."
  type = object({
    instance_class               = optional(string, "db.t4g.micro")
    multi_az                     = optional(bool, false)
    backup_retention_days        = optional(number, 1)
    performance_insights_enabled = optional(bool, false)
    apply_immediately            = optional(bool, true)
  })
  default = {}
}

variable "redis" {
  description = "ElastiCache Redis (response cache, shared rate-limit and spend counters)."
  type = object({
    node_type               = optional(string, "cache.t4g.micro")
    num_cache_clusters      = optional(number, 1) # 2+ = replica with automatic failover across AZs
    snapshot_retention_days = optional(number, 0)
    apply_immediately       = optional(bool, true)
  })
  default = {}
}

variable "gpu" {
  description = "Phase 3 vLLM tier (enable_gpu_inference)."
  type = object({
    use_spot          = optional(bool, false) # ~60-70% cheaper, may be interrupted
    max_instances     = optional(number, 1)
    desired_count     = optional(number, 1)
    schedule_enabled  = optional(bool, true) # scale to zero outside working hours
    schedule_timezone = optional(string, "Asia/Kolkata")
    schedule_start    = optional(string, "08:45")
    schedule_stop     = optional(string, "20:00")
    schedule_days     = optional(list(string), ["MON", "TUE", "WED", "THU", "FRI"])
  })
  default = {}
}

# --- Protection and retention ----------------------------------------------------------------------------

variable "protect_data" {
  description = <<-EOT
    Production safety switch. true: deletion protection on the database, ALBs and Cognito pool, final DB
    snapshot, 30-day recovery window on secrets and the KMS key, and no force-delete of ECR repositories or
    buckets that hold images, documents or audit logs. false (dev): everything can be destroyed and re-created at once.
  EOT
  type        = bool
  default     = false
}

variable "allow_ecs_exec" {
  description = "ECS Exec into running tasks (debugging). Off in prod: nobody gets a shell next to production data."
  type        = bool
  default     = true
}

variable "log_retention_days" {
  description = "CloudWatch log retention by kind of log group."
  type = object({
    services   = optional(number, 30) # API, gateway, agent tasks
    functions  = optional(number, 14) # ingestion and tool Lambdas, GPU tier, Redis
    edge       = optional(number, 30) # API Gateway access logs, WAF
    flow_logs  = optional(number, 14) # VPC flow logs
    audit_days = optional(number, 90) # CloudTrail + Bedrock invocation logs in S3
  })
  default = {}
}

# --- Release strategy (Phase 8) ----------------------------------------------------------------------------

variable "deployment_strategy" {
  description = "ROLLING (dev) or BLUE_GREEN (prod) for the API, gateway and agent services; see infra/modules/ecs-service."
  type        = string
  default     = "ROLLING"
}

variable "bake_time_minutes" {
  description = "BLUE_GREEN: minutes the previous revision stays ready for an instant rollback after the switch."
  type        = number
  default     = 10
}
