variable "name" {
  description = "Web ACL name."
  type        = string
}

variable "resource_arns" {
  description = "ALBs to protect, by a static key (e.g. { agent = arn, api = arn })."
  type        = map(string)
}

variable "rate_limit_per_5min" {
  description = "Requests per client IP per 5 minutes before WAF blocks."
  type        = number
  default     = 300
}

variable "common_rules_count_only" {
  description = "Core rule set rules to only count (not block), e.g. SizeRestrictions_BODY for large prompts."
  type        = list(string)
  default     = []
}

variable "kms_key_arn" {
  description = "KMS key for the WAF log group."
  type        = string
  default     = null
}

variable "log_retention_days" {
  description = "WAF log retention."
  type        = number
  default     = 30
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}
