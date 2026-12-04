# Re-exported from the platform module (infra/platform/outputs.tf): scripts and the Makefile read these by name.
output "ecr_repository_url" {
  value = module.platform.ecr_repository_url
}

output "service_url" {
  value = module.platform.service_url
}

output "cluster_name" {
  value = module.platform.cluster_name
}

output "service_name" {
  value = module.platform.service_name
}

output "log_group_name" {
  value = module.platform.log_group_name
}

output "gateway_ecr_repository_url" {
  value = module.platform.gateway_ecr_repository_url
}

output "gateway_url" {
  description = "OpenAI-compatible base URL (inside the VPC): <gateway_url>/v1/chat/completions with model fast or smart."
  value       = module.platform.gateway_url
}

output "gateway_cluster_name" {
  value = module.platform.gateway_cluster_name
}

output "gateway_service_name" {
  value = module.platform.gateway_service_name
}

output "gateway_log_group_name" {
  value = module.platform.gateway_log_group_name
}

output "gateway_master_key_secret_arn" {
  description = "Read with: aws secretsmanager get-secret-value --secret-id <arn> --query SecretString --output text"
  value       = module.platform.gateway_master_key_secret_arn
}

output "gateway_model_ids" {
  description = "Bedrock models the gateway may invoke (from gateway/config.yaml)."
  value       = module.platform.gateway_model_ids
}

output "gateway_db_address" {
  value = module.platform.gateway_db_address
}

output "gateway_redis_endpoint" {
  value = module.platform.gateway_redis_endpoint
}

output "tenant_secret_prefix" {
  description = "Secrets Manager prefix where tenant virtual keys are stored."
  value       = module.platform.tenant_secret_prefix
}

output "gpu_weights_s3_uri" {
  description = "Upload the model folder here (make gpu-weights)."
  value       = module.platform.gpu_weights_s3_uri
}

output "gpu_vllm_ecr_repository_url" {
  value = module.platform.gpu_vllm_ecr_repository_url
}

output "gpu_weights_sync_ecr_repository_url" {
  value = module.platform.gpu_weights_sync_ecr_repository_url
}

output "gpu_cluster_name" {
  value = module.platform.gpu_cluster_name
}

output "gpu_service_name" {
  value = module.platform.gpu_service_name
}

output "gpu_autoscaling_group_name" {
  value = module.platform.gpu_autoscaling_group_name
}

output "gpu_log_group_name" {
  value = module.platform.gpu_log_group_name
}

output "gpu_schedule" {
  value = module.platform.gpu_schedule
}

output "kb_bucket" {
  description = "Upload knowledge-base documents here (make kb-upload)."
  value       = module.platform.kb_bucket
}

output "ingestion_function_name" {
  description = "RAG ingestion Lambda."
  value       = module.platform.ingestion_function_name
}

output "ingestion_log_group_name" {
  description = "RAG ingestion logs (one JSON line per document)."
  value       = module.platform.ingestion_log_group_name
}

output "mock_tools_function_prefix" {
  description = "Tool functions: <prefix><tool-name>, one IAM role each."
  value       = module.platform.mock_tools_function_prefix
}

output "mock_tools_function_names" {
  description = "Tool name -> function name."
  value       = module.platform.mock_tools_function_names
}

output "db_bootstrap_function_name" {
  description = "Creates databases, schema and the IAM-auth Postgres users."
  value       = module.platform.db_bootstrap_function_name
}

output "agent_ecr_repository_url" {
  description = "Agent image repository (push linux/arm64)."
  value       = module.platform.agent_ecr_repository_url
}

output "agent_url" {
  description = "Internal URL of the agent on Fargate."
  value       = module.platform.agent_url
}

output "agent_cluster_name" {
  description = "ECS cluster of the Fargate agent."
  value       = module.platform.agent_cluster_name
}

output "agent_service_name" {
  description = "ECS service of the Fargate agent."
  value       = module.platform.agent_service_name
}

output "agent_log_group_name" {
  description = "Fargate agent logs."
  value       = module.platform.agent_log_group_name
}

output "agent_key_secret_name" {
  description = "Secrets Manager name of the agent's LiteLLM key (created by make gateway-tenants)."
  value       = module.platform.agent_key_secret_name
}

output "agentcore_runtime_arn" {
  description = "AgentCore Runtime ARN of the agent."
  value       = module.platform.agentcore_runtime_arn
}

output "agentcore_runtime_id" {
  description = "AgentCore Runtime ID (logs: /aws/bedrock-agentcore/runtimes/<id>-DEFAULT)."
  value       = module.platform.agentcore_runtime_id
}

output "agentcore_gateway_url" {
  description = "MCP URL of the AgentCore Gateway with the support tools."
  value       = module.platform.agentcore_gateway_url
}

output "agentcore_gateway_id" {
  description = "AgentCore Gateway ID."
  value       = module.platform.agentcore_gateway_id
}

output "kms_key_arn" {
  description = "Platform KMS key."
  value       = module.platform.kms_key_arn
}

output "audit_bucket" {
  description = "CloudTrail (cloudtrail/) and Bedrock invocation logs (bedrock/)."
  value       = module.platform.audit_bucket
}

output "cloudtrail_name" {
  description = "CloudTrail trail."
  value       = module.platform.cloudtrail_name
}

output "guardduty_detector_id" {
  description = "GuardDuty detector (null if an existing one is used)."
  value       = module.platform.guardduty_detector_id
}

output "cognito_user_pool_id" {
  description = "Cognito user pool."
  value       = module.platform.cognito_user_pool_id
}

output "cognito_client_id" {
  description = "Cognito app client (audience of ID tokens)."
  value       = module.platform.cognito_client_id
}

output "cognito_login_url" {
  description = "Managed login page."
  value       = module.platform.cognito_login_url
}

output "api_url" {
  description = "Public HTTPS URL: POST /agent/invocations and /v1/chat with Authorization: Bearer <Cognito ID token>."
  value       = module.platform.api_url
}

output "api_access_log_group" {
  description = "API Gateway access logs."
  value       = module.platform.api_access_log_group
}

output "waf_web_acl_name" {
  description = "WAF web ACL on the internal ALBs."
  value       = module.platform.waf_web_acl_name
}

output "waf_log_group" {
  description = "WAF logs."
  value       = module.platform.waf_log_group
}

output "guardrail_id" {
  description = "Bedrock guardrail ID."
  value       = module.platform.guardrail_id
}

output "guardrail_version" {
  description = "Guardrail version pinned in the gateway."
  value       = module.platform.guardrail_version
}

output "cost_dashboard_url" {
  description = "Per-tenant cost dashboard (CloudWatch)."
  value       = module.platform.cost_dashboard_url
}

output "cost_dashboard_name" {
  value = module.platform.cost_dashboard_name
}

output "cost_metrics_namespace" {
  value = module.platform.cost_metrics_namespace
}

output "otel_collector_repository_url" {
  value = module.platform.otel_collector_repository_url
}

output "tracing_enabled" {
  value = module.platform.tracing_enabled
}

output "xray_traces_url" {
  description = "X-Ray traces in the CloudWatch console."
  value       = module.platform.xray_traces_url
}

output "ops_dashboard_url" {
  value = module.platform.ops_dashboard_url
}

output "ops_dashboard_name" {
  value = module.platform.ops_dashboard_name
}

output "alarm_topic_arn" {
  value = module.platform.alarm_topic_arn
}

output "alarm_names" {
  value = module.platform.alarm_names
}

output "loadtest" {
  description = "What scripts/run_loadtest.sh needs to start the k6 task."
  value       = module.platform.loadtest
}
