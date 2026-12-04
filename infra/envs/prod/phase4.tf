# Phase 4: RAG and the agent (infra/platform/phase4.tf)

variable "enable_agent" {
  description = "Phase 4: ingestion, mock tools and the agent on Fargate."
  type        = bool
  default     = true
}

variable "enable_agentcore" {
  description = "Phase 4: also host the agent on AgentCore Runtime. Off in prod: the Fargate agent is the production path (ADR 0006)."
  type        = bool
  default     = false
}

variable "agent_image_tag" {
  description = "Agent image tag (ARM64). Empty = image_tag (CI builds every image with the same git SHA)."
  type        = string
  default     = ""
}

variable "agentcore_az_ids" {
  description = "AZ IDs where AgentCore Runtime can place VPC ENIs (us-east-1). Private subnets outside them are skipped."
  type        = list(string)
  default     = ["use1-az1", "use1-az2", "use1-az4"]
}
