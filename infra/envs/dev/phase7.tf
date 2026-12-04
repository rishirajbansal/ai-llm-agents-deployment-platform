# Phase 7: observability, evaluation and reliability (infra/platform/phase7.tf)

variable "enable_tracing" {
  description = "Run the ADOT collector sidecar in the API, gateway and agent tasks and send traces to X-Ray."
  type        = bool
  default     = true
}

variable "otel_collector_tag" {
  description = "ADOT collector image tag in the otel-collector ECR repo (recorded by make otel-image). Empty = no sidecar yet."
  type        = string
  default     = ""
}

variable "loadtest_image_tag" {
  description = "k6 image tag (recorded by make loadtest-image)."
  type        = string
  default     = "latest"
}

variable "alarm_email" {
  description = "E-mail address subscribed to the ops alarm topic (confirm the subscription e-mail). null = no subscription."
  type        = string
  default     = null
}
