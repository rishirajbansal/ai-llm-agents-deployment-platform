variable "name" {
  description = "Prefix for the dashboard, alarms, metric filters and SNS topic."
  type        = string
}

variable "kms_key_arn" {
  description = "KMS key for the SNS alarm topic (its key policy must allow cloudwatch.amazonaws.com)."
  type        = string
}

variable "alarm_email" {
  description = "E-mail subscribed to the alarm topic (AWS sends a confirmation e-mail). null = no subscription."
  type        = string
  default     = null
}

variable "runbook_base" {
  description = "Where the runbooks live, put in front of each file name in alarm descriptions (repo path or URL)."
  type        = string
  default     = "docs/runbooks"
}

variable "services" {
  description = "ECS services behind an ALB, by a static key (api, gateway, agent)."
  type = map(object({
    title                   = string
    alb_arn_suffix          = string
    target_group_arn_suffix = string
    cluster_name            = string
    service_name            = string
    max_capacity            = number
    p95_latency_seconds     = number # ALB target response time SLO
    runbook_errors          = string # runbook for 5xx (file name in runbook_base)
    # BLUE_GREEN services: the second target group; health alarms then sum both, since the active one alternates.
    # blue_green is a plain bool so the alarm's shape is known at plan time (the suffix isn't, for a new service).
    blue_green                        = optional(bool, false)
    alternate_target_group_arn_suffix = optional(string)
  }))
}

variable "gateway_log_group_name" {
  description = "LiteLLM gateway log group (llm_cost lines from gateway/cost_logger.py)."
  type        = string
}

variable "agent_log_group_name" {
  description = "Fargate agent log group (turn lines and guardrail blocks). null without Phase 4."
  type        = string
  default     = null
}

variable "cost_namespace" {
  description = "Namespace of the Phase 6 cost metrics (Requests, Errors, ...)."
  type        = string
  default     = "LLMPlatform/Cost"
}

variable "namespace" {
  description = "Namespace for the metrics this module derives from logs."
  type        = string
  default     = "LLMPlatform/Ops"
}

variable "lambda_function_names" {
  description = "Tool and ingestion Lambdas to chart and alarm on (alarm uses up to 10)."
  type        = list(string)
  default     = []
}

variable "rds_instance_id" {
  description = "Gateway / checkpoint Postgres instance."
  type        = string
  default     = null
}

variable "monitor_rds" {
  description = "Alarm on Postgres CPU and free storage. A plain flag (not rds_instance_id != null) so the alarm set is known at plan time even before the database exists."
  type        = bool
  default     = true
}

variable "redis_cluster_id" {
  description = "ElastiCache cache cluster id (replication group id + \"-001\")."
  type        = string
  default     = null
}

variable "api_gateway_id" {
  description = "HTTP API id (front door). null = no front-door widgets/alarm."
  type        = string
  default     = null
}

variable "monitor_api_gateway" {
  description = "Alarm on API Gateway 5xx. A plain flag (not api_gateway_id != null) so the alarm set is known at plan time even before the API exists."
  type        = bool
  default     = true
}

variable "waf_web_acl_name" {
  description = "WAF web ACL name for the blocked/allowed chart."
  type        = string
  default     = null
}

variable "cost_dashboard_name" {
  description = "Phase 6 cost dashboard, linked from this dashboard."
  type        = string
  default     = null
}

variable "thresholds" {
  description = "Alarm thresholds."
  type = object({
    llm_p95_latency_ms     = optional(number, 8000) # gateway call latency (cache misses), 15 minutes
    llm_errors_5min        = optional(number, 5)    # failed model calls in 5 minutes
    service_5xx_5min       = optional(number, 5)    # 5xx from an ALB (target + ELB) in 5 minutes
    guardrail_blocks_15min = optional(number, 10)   # agent turns blocked by the guardrail in 15 minutes
    rds_cpu_percent        = optional(number, 80)
    rds_free_storage_gb    = optional(number, 2)
    api_5xx_5min           = optional(number, 5)
  })
  default = {}
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}

variable "monitor_agent" {
  description = "Agent metric filters, alarms and dashboard widgets (agent_log_group_name must be set). A plain bool: for_each can't depend on the log group name, which is unknown until the agent exists."
  type        = bool
  default     = false
}
