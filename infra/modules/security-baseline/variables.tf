variable "name" {
  description = "Name prefix (key alias, trail, bucket)."
  type        = string
}

variable "key_deletion_window_days" {
  description = "Days a scheduled key deletion can still be cancelled (7-30)."
  type        = number
  default     = 7
}

variable "audit_retention_days" {
  description = "Days CloudTrail and Bedrock invocation logs are kept in the audit bucket."
  type        = number
  default     = 90
}

variable "force_destroy_audit_bucket" {
  description = "Allow terraform destroy to delete the audit bucket with logs inside (dev only)."
  type        = bool
  default     = false
}

variable "data_event_bucket_arns" {
  description = "Buckets whose object writes/deletes CloudTrail records (e.g. the RAG docs bucket)."
  type        = list(string)
  default     = []
}

variable "create_guardduty_detector" {
  description = "Create the GuardDuty detector. Set false if the account/region already has one (only one is allowed)."
  type        = bool
  default     = true
}

variable "guardduty_features" {
  description = "GuardDuty protection plans to enable."
  type        = list(string)
  default     = ["S3_DATA_EVENTS", "RDS_LOGIN_EVENTS", "LAMBDA_NETWORK_LOGS"]
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}

variable "manage_invocation_logging" {
  description = "Own the account's Bedrock model invocation logging setting (one per account + region). false when another environment in the same account owns it."
  type        = bool
  default     = true
}
