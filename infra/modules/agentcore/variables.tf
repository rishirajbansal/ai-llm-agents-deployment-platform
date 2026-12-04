variable "name" {
  description = "Name prefix. Runtime names allow letters, digits and underscores only; hyphens are converted."
  type        = string
}

variable "container_uri" {
  description = "ARM64 agent image in ECR (the same image the Fargate service runs)."
  type        = string
}

variable "ecr_repository_arn" {
  description = "ECR repository of the image (pull permission for the runtime role)."
  type        = string
}

variable "vpc_id" {
  description = "VPC for the runtime's ENIs (VPC network mode)."
  type        = string
}

variable "subnet_ids" {
  description = "Private subnets. They must be in AZs AgentCore supports (us-east-1: use1-az1, use1-az2, use1-az4)."
  type        = list(string)
}

variable "endpoint_security_group_id" {
  description = "Security group of the interface VPC endpoints (Bedrock, Secrets Manager, AgentCore Gateway)."
  type        = string
}

variable "s3_prefix_list_id" {
  description = "Prefix list of the S3 gateway endpoint. In VPC mode the runtime pulls the image through its ENIs, and ECR serves image layers from S3."
  type        = string
}

variable "llm_gateway" {
  description = "The Phase 2 LiteLLM gateway: internal URL, its ALB security group and listener port."
  type = object({
    url               = string
    security_group_id = string
    port              = number
  })
}

variable "gateway_key_secret_name" {
  description = "Secrets Manager name of the agent's tenant key ({\"key\": \"sk-...\"}), written by provision_tenants.py."
  type        = string
}

variable "database" {
  description = "Postgres connection for RAG search and LangGraph checkpoints."
  type = object({
    host              = string
    port              = number
    security_group_id = string
    resource_id       = string # DbiResourceId for rds-db:connect
  })
}

variable "checkpoint_db_name" {
  description = "Database for LangGraph checkpoints (shared with the Fargate agent, so a thread can move between them)."
  type        = string
  default     = "agent"
}

variable "agent_model" {
  description = "LiteLLM alias the agent calls."
  type        = string
  default     = "agent"
}

variable "tools_function_arns" {
  description = "Tool name -> Lambda ARN (one function per tool), exposed as MCP tools by the AgentCore Gateway."
  type        = map(string)
}

variable "idle_session_timeout" {
  description = "Seconds an idle session's microVM is kept before it is stopped (state survives in Postgres)."
  type        = number
  default     = 900
}

variable "max_session_lifetime" {
  description = "Maximum lifetime of a session's microVM in seconds."
  type        = number
  default     = 3600
}

variable "log_level" {
  description = "Agent log level."
  type        = string
  default     = "INFO"
}

variable "tags" {
  description = "Extra tags."
  type        = map(string)
  default     = {}
}
