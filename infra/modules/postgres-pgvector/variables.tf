variable "name" {
  description = "Identifier prefix for the instance and its resources."
  type        = string
}

variable "vpc_id" {
  description = "VPC ID."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets in at least two AZs (DB subnet group requirement)."
  type        = list(string)
}

variable "allowed_security_groups" {
  description = "Map of label => security group ID allowed to connect on the DB port, e.g. { gateway = module.gateway.task_security_group_id }. Static keys keep for_each plannable."
  type        = map(string)
  default     = {}
}

variable "database_name" {
  description = "Initial database created on the instance."
  type        = string
  default     = "app"
}

variable "username" {
  description = "Master username."
  type        = string
  default     = "dbadmin"
}

variable "password" {
  description = "Master password (store it in Secrets Manager too; see the environment's main.tf)."
  type        = string
  sensitive   = true
}

variable "engine_version" {
  description = "PostgreSQL major or major.minor version. pgvector is available on all current RDS PostgreSQL versions."
  type        = string
  default     = "17"
}

variable "instance_class" {
  description = "Instance class. db.t4g.micro for dev, db.t4g.medium or db.r7g.large and up for prod."
  type        = string
  default     = "db.t4g.micro"
}

variable "allocated_storage" {
  description = "Initial storage (GiB, gp3)."
  type        = number
  default     = 20
}

variable "max_allocated_storage" {
  description = "Storage autoscaling ceiling (GiB). 0 disables autoscaling."
  type        = number
  default     = 100
}

variable "multi_az" {
  description = "Standby in a second AZ with automatic failover (prod)."
  type        = bool
  default     = false
}

variable "backup_retention_days" {
  description = "Automated backup retention (0 disables backups)."
  type        = number
  default     = 7
}

variable "deletion_protection" {
  description = "Block deletion (prod)."
  type        = bool
  default     = false
}

variable "skip_final_snapshot" {
  description = "Skip the final snapshot on destroy (dev)."
  type        = bool
  default     = false
}

variable "kms_key_arn" {
  description = "KMS key for storage encryption. Null uses the AWS managed aws/rds key."
  type        = string
  default     = null
}

variable "performance_insights_enabled" {
  description = "Enable Performance Insights (not available on every instance class)."
  type        = bool
  default     = false
}

variable "log_min_duration_ms" {
  description = "Log statements slower than this (ms); -1 disables."
  type        = number
  default     = 1000
}

variable "apply_immediately" {
  description = "Apply modifications immediately instead of in the maintenance window."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}
