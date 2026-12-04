# Phase 4: RAG and the agent (infra/platform/phase4.tf)

variable "enable_agent" {
  description = "Phase 4: ingestion, mock tools and the agent on Fargate."
  type        = bool
  default     = true
}

variable "enable_agentcore" {
  description = "Phase 4: the same agent on AgentCore Runtime with tools behind AgentCore Gateway (needs enable_agent)."
  type        = bool
  default     = true
}

variable "agent_image_tag" {
  description = "Tag of the agent image (ARM64) in the agent ECR repository; set by make agent-image or CI."
  type        = string
  default     = "latest"
}

variable "agentcore_az_ids" {
  description = "AZ IDs where AgentCore Runtime can place VPC ENIs (us-east-1). Private subnets outside them are skipped."
  type        = list(string)
  default     = ["use1-az1", "use1-az2", "use1-az4"]
}
