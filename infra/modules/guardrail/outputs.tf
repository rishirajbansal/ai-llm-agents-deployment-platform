output "guardrail_id" {
  description = "Guardrail ID (guardrailIdentifier)."
  value       = aws_bedrock_guardrail.this.guardrail_id
}

output "guardrail_arn" {
  description = "Guardrail ARN (bedrock:ApplyGuardrail permission)."
  value       = aws_bedrock_guardrail.this.guardrail_arn
}

output "guardrail_version" {
  description = "Pinned version used by the gateway."
  value       = aws_bedrock_guardrail_version.this.version
}
