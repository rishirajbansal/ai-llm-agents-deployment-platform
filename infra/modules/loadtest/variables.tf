variable "name" {
  description = "Name of the ECR repo, log group, task family and security group."
  type        = string
}

variable "vpc_id" {
  type = string
}

variable "endpoint_security_group_id" {
  description = "Security group of the interface VPC endpoints."
  type        = string
}

variable "s3_prefix_list_id" {
  description = "S3 prefix list (ECR image layers through the gateway endpoint)."
  type        = string
}

variable "target_security_group_ids" {
  description = "ALB security groups the test may call on port 80, by a static key (e.g. { gateway = sg-... })."
  type        = map(string)
}

variable "secrets" {
  description = "Environment variable => Secrets Manager ARN for the k6 container (e.g. LITELLM_MASTER_KEY)."
  type        = map(string)
  default     = {}
}

variable "image_tag" {
  description = "Tag of the k6 image in this module's ECR repo (make loadtest-image)."
  type        = string
  default     = "latest"
}

variable "task_cpu" {
  description = "k6 task CPU units (1 vCPU drives a few hundred requests/s of short LLM calls)."
  type        = number
  default     = 1024
}

variable "task_memory" {
  type    = number
  default = 2048
}

variable "kms_key_arn" {
  description = "KMS key for the log group."
  type        = string
  default     = null
}

variable "tags" {
  type    = map(string)
  default = {}
}
