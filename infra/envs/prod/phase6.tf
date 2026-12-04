# Phase 6: cost engineering (infra/platform/phase6.tf)

variable "cost_alarm_topic_arn" {
  description = "SNS topic for the tenant daily cost alarms (null = alarms only in the console)."
  type        = string
  default     = null
}
