output "runtime_arn" {
  description = "Agent runtime ARN (aws bedrock-agentcore invoke-agent-runtime --agent-runtime-arn ...)."
  value       = aws_bedrockagentcore_agent_runtime.this.agent_runtime_arn
}

output "runtime_id" {
  description = "Agent runtime ID (log group /aws/bedrock-agentcore/runtimes/<id>-DEFAULT)."
  value       = aws_bedrockagentcore_agent_runtime.this.agent_runtime_id
}

output "runtime_version" {
  description = "Current runtime version (a new one on every image or config change)."
  value       = aws_bedrockagentcore_agent_runtime.this.agent_runtime_version
}

output "gateway_id" {
  description = "AgentCore Gateway ID."
  value       = aws_bedrockagentcore_gateway.this.gateway_id
}

output "gateway_url" {
  description = "MCP endpoint of the tools gateway (IAM / SigV4)."
  value       = aws_bedrockagentcore_gateway.this.gateway_url
}

output "gateway_arn" {
  description = "Gateway ARN (grant bedrock-agentcore:InvokeGateway on it to other callers)."
  value       = aws_bedrockagentcore_gateway.this.gateway_arn
}

output "runtime_security_group_id" {
  description = "Security group of the runtime ENIs (allowed into the database)."
  value       = aws_security_group.runtime.id
}

output "runtime_role_arn" {
  description = "Execution role of the runtime."
  value       = aws_iam_role.runtime.arn
}
