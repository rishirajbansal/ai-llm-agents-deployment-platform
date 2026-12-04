variable "name" {
  description = "Replication group ID prefix (max 40 characters, lowercase)."
  type        = string
}

variable "vpc_id" {
  description = "VPC ID."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets for the cache nodes."
  type        = list(string)
}

variable "allowed_security_groups" {
  description = "Map of label => security group ID allowed to connect on 6379, e.g. { gateway = module.gateway.task_security_group_id }."
  type        = map(string)
  default     = {}
}

variable "engine" {
  description = "\"redis\" (Redis OSS) or \"valkey\" (Redis-compatible fork, lower price on ElastiCache). Clients are the same."
  type        = string
  default     = "redis"

  validation {
    condition     = contains(["redis", "valkey"], var.engine)
    error_message = "engine must be redis or valkey."
  }
}

variable "engine_version" {
  description = "Engine version, e.g. 7.1 for redis or 8.0 for valkey."
  type        = string
  default     = "7.1"
}

variable "node_type" {
  description = "Node type. cache.t4g.micro for dev, cache.t4g.small / cache.r7g.large for prod."
  type        = string
  default     = "cache.t4g.micro"
}

variable "num_cache_clusters" {
  description = "Number of nodes (1 primary + replicas). 2 or more enables automatic failover and Multi-AZ."
  type        = number
  default     = 1
}

variable "auth_token" {
  description = "AUTH token (16-128 printable characters, no @, \" or /). Required with in-transit encryption."
  type        = string
  sensitive   = true
}

variable "snapshot_retention_days" {
  description = "Daily snapshot retention (0 disables). Cache and counters can be rebuilt, so 0-1 is typical."
  type        = number
  default     = 0
}

variable "log_retention_days" {
  description = "Retention of the slow log in CloudWatch."
  type        = number
  default     = 14
}

variable "apply_immediately" {
  description = "Apply modifications immediately instead of in the maintenance window."
  type        = bool
  default     = false
}

variable "kms_key_arn" {
  description = "Customer-managed KMS key for encryption at rest. Null uses the ElastiCache default key. Changing it replaces the cluster."
  type        = string
  default     = null
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}
