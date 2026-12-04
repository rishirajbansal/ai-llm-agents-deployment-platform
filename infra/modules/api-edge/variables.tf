variable "name" {
  description = "API name."
  type        = string
}

variable "vpc_id" {
  description = "VPC of the backends."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets for the VPC link ENIs."
  type        = list(string)
}

variable "issuer" {
  description = "Cognito issuer URL (https://cognito-idp.<region>.amazonaws.com/<pool id>)."
  type        = string
}

variable "client_id" {
  description = "Cognito app client ID: the expected audience of ID tokens."
  type        = string
}

variable "backends" {
  description = "Internal ALBs reachable through the VPC link."
  type = map(object({
    listener_arn          = string
    alb_security_group_id = string
    port                  = number
  }))
}

variable "routes" {
  description = "Public route path -> backend. backend_path rewrites the path; public = no token required."
  type = map(object({
    method       = string
    backend      = string
    backend_path = optional(string)
    public       = optional(bool, false)
  }))
}

variable "throttle_rate" {
  description = "Steady-state requests per second for the whole API."
  type        = number
  default     = 10
}

variable "throttle_burst" {
  description = "Burst limit."
  type        = number
  default     = 20
}

variable "kms_key_arn" {
  description = "KMS key for the access log group."
  type        = string
  default     = null
}

variable "log_retention_days" {
  description = "Access log retention."
  type        = number
  default     = 30
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}
