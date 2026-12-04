variable "name" {
  description = "Name prefix for the bucket, function, role and security group."
  type        = string
}

variable "package_path" {
  description = "Lambda zip built by `make ingestion-package` (code + Linux arm64 wheels)."
  type        = string
}

variable "vpc_id" {
  description = "VPC of the database."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets for the function's ENIs."
  type        = list(string)
}

variable "endpoint_security_group_id" {
  description = "Security group of the interface VPC endpoints (Bedrock runtime, Secrets Manager)."
  type        = string
}

variable "s3_prefix_list_id" {
  description = "Prefix list of the S3 gateway endpoint."
  type        = string
}

variable "database" {
  description = "Postgres connection (the Phase 2 RDS instance). The chunks go to their own database, rag_db_name."
  type = object({
    host                = string
    port                = number
    user                = string # master user: used only by the bootstrap function
    password_secret_arn = string # master password: readable only by the bootstrap function
    security_group_id   = string
    resource_id         = string # DbiResourceId for rds-db:connect
  })
}

variable "rag_db_name" {
  description = "Database that holds doc_chunks (created on first run)."
  type        = string
  default     = "rag"
}

variable "checkpoint_db_name" {
  description = "Database for the agent's LangGraph checkpoints (created by the bootstrap, owned by agent_app)."
  type        = string
  default     = "agent"
}

variable "kms_key_arn" {
  description = "Customer-managed KMS key for the docs bucket and log groups (null = AWS-managed encryption)."
  type        = string
  default     = null
}

variable "embedding_model_id" {
  description = "Bedrock embedding model."
  type        = string
  default     = "amazon.titan-embed-text-v2:0"
}

variable "master_iam_auth" {
  description = "The master user signs in with IAM tokens (LiteLLM with IAM_TOKEN_DB_AUTH): the bootstrap keeps it in rds_iam instead of removing that membership."
  type        = bool
  default     = false
}

variable "embedding_dimensions" {
  description = "Titan v2 output size: 256, 512 or 1024. Changing it needs a new table (drop doc_chunks)."
  type        = number
  default     = 1024

  validation {
    condition     = contains([256, 512, 1024], var.embedding_dimensions)
    error_message = "Titan Text Embeddings V2 supports 256, 512 or 1024 dimensions."
  }
}

variable "chunk_chars" {
  description = "Maximum chunk size in characters (~4 characters per token)."
  type        = number
  default     = 2000
}

variable "chunk_overlap" {
  description = "Characters repeated from the end of the previous chunk."
  type        = number
  default     = 200
}

variable "reserved_concurrency" {
  description = "Max parallel ingestion runs (null = unreserved). Needs an account Lambda limit above 10."
  type        = number
  default     = null
}

variable "force_destroy_bucket" {
  description = "Allow terraform destroy to delete a non-empty docs bucket (dev)."
  type        = bool
  default     = false
}

variable "log_retention_days" {
  description = "CloudWatch log retention."
  type        = number
  default     = 14
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}

variable "tracing_mode" {
  description = "Lambda X-Ray tracing: Active (segment per invocation, joins the caller's trace) or PassThrough."
  type        = string
  default     = "Active"
}

