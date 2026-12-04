# Phase 5: security (infra/platform/phase5.tf)

variable "create_guardduty_detector" {
  description = "Create the GuardDuty detector. Set false if this account/region already has one."
  type        = bool
  default     = true
}

variable "manage_bedrock_invocation_logging" {
  description = "Own the account's Bedrock model invocation logging setting (one per account + region)."
  type        = bool
  default     = true
}
