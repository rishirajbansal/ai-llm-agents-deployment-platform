variable "name" {
  description = "Name prefix: functions are <name>-<tool-name>, tables <name>-<table>."
  type        = string
}

variable "source_dir" {
  description = "services/mock-tools (data.py is hashed to re-seed when the data changes)."
  type        = string
}

variable "package_path" {
  description = "Lambda zip built by `make tools-package` (code + Linux arm64 wheels for psycopg)."
  type        = string
}

variable "kms_key_arn" {
  description = "Customer-managed KMS key for the tables and log groups."
  type        = string
}

variable "embedding_model_id" {
  description = "Embedding model used by search_docs."
  type        = string
  default     = "amazon.titan-embed-text-v2:0"
}

variable "embedding_dimensions" {
  description = "Must match ingestion."
  type        = number
  default     = 1024
}

variable "search" {
  description = "Network and database settings for the search_docs function (VPC, RDS via IAM auth as rag_reader)."
  type = object({
    vpc_id                     = string
    subnet_ids                 = list(string)
    endpoint_security_group_id = string
    db_host                    = string
    db_port                    = number
    db_security_group_id       = string
    db_resource_id             = string
    rag_db_name                = optional(string, "rag")
  })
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

