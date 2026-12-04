# Phase 5: security (infra/platform/phase5.tf)
#
# GuardDuty and Bedrock invocation logging are one per account + region. In a prod account of its own (the
# recommended setup) prod owns both. If prod shares dev's account, set both to false in terraform.tfvars:
# dev already owns them, and a second owner would fail (GuardDuty) or take the logs over (Bedrock).

variable "create_guardduty_detector" {
  description = "Create the GuardDuty detector. false if this account/region already has one."
  type        = bool
  default     = true
}

variable "manage_bedrock_invocation_logging" {
  description = "Own the account's Bedrock model invocation logging setting. false if dev in the same account owns it."
  type        = bool
  default     = true
}
