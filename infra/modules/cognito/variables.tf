variable "name" {
  description = "User pool name."
  type        = string
}

variable "domain_prefix" {
  description = "Prefix of the managed login domain (<prefix>.auth.<region>.amazoncognito.com); globally unique."
  type        = string
}

variable "callback_urls" {
  description = "Allowed OAuth redirect URLs after login."
  type        = list(string)
  default     = ["http://localhost:8765/callback"]
}

variable "logout_urls" {
  description = "Allowed redirect URLs after logout."
  type        = list(string)
  default     = ["http://localhost:8765/"]
}

variable "mfa" {
  description = "OFF, OPTIONAL or ON (TOTP)."
  type        = string
  default     = "OPTIONAL"
}

variable "deletion_protection" {
  description = "Protect the user pool from deletion."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}
