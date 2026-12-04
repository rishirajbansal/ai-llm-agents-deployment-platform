variable "name" {
  description = "Guardrail name."
  type        = string
}

variable "prompt_attack_strength" {
  description = "Prompt-attack filter strength on input: LOW, MEDIUM or HIGH."
  type        = string
  default     = "HIGH"
}

variable "version_label" {
  description = "Free text recorded in the version description (bump to document a change)."
  type        = string
  default     = "phase5"
}

variable "kms_key_arn" {
  description = "KMS key for the guardrail configuration."
  type        = string
  default     = null
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}
