variable "name" {
  description = "Dashboard name; also the prefix of the metric filters and alarms."
  type        = string
}

variable "log_group_name" {
  description = "Gateway (LiteLLM) log group that receives the llm_cost lines from gateway/cost_logger.py."
  type        = string
}

variable "namespace" {
  description = "CloudWatch namespace for the cost metrics."
  type        = string
  default     = "LLMPlatform/Cost"
}

variable "tenant_monthly_budgets_usd" {
  description = "Optional alarms: tenant (LiteLLM team alias) => monthly budget in USD. Alarms when a day costs more than 1/30 of it."
  type        = map(number)
  default     = {}
}

variable "alarm_topic_arn" {
  description = "SNS topic for the tenant cost alarms (null = alarms only show in the console)."
  type        = string
  default     = null
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}
