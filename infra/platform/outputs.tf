# Every output the scripts and Makefile read (terraform output <name>), re-exported by each environment root.

# --- Phases 1-3 ---

output "ecr_repository_url" {
  value = module.llm_service.ecr_repository_url
}

output "service_url" {
  value = module.llm_service.service_url
}

output "cluster_name" {
  value = module.llm_service.cluster_name
}

output "service_name" {
  value = module.llm_service.service_name
}

output "log_group_name" {
  value = module.llm_service.log_group_name
}

output "gateway_ecr_repository_url" {
  value = module.gateway.ecr_repository_url
}

output "gateway_url" {
  description = "OpenAI-compatible base URL (inside the VPC): <gateway_url>/v1/chat/completions with model fast or smart."
  value       = module.gateway.service_url
}

output "gateway_cluster_name" {
  value = module.gateway.cluster_name
}

output "gateway_service_name" {
  value = module.gateway.service_name
}

output "gateway_log_group_name" {
  value = module.gateway.log_group_name
}

output "gateway_master_key_secret_arn" {
  description = "Read with: aws secretsmanager get-secret-value --secret-id <arn> --query SecretString --output text"
  value       = aws_secretsmanager_secret.litellm_master_key.arn
}

output "gateway_model_ids" {
  description = "Bedrock models the gateway may invoke (from gateway/config.yaml)."
  value       = local.gateway_model_ids
}

output "gateway_db_address" {
  value = module.gateway_db.address
}

output "gateway_redis_endpoint" {
  value = module.gateway_redis.primary_endpoint_address
}

output "tenant_secret_prefix" {
  description = "Secrets Manager prefix where tenant virtual keys are stored."
  value       = local.tenant_secret_prefix
}

output "gpu_weights_s3_uri" {
  description = "Upload the model folder here (make gpu-weights)."
  value       = try(module.gpu_inference[0].weights_s3_uri, null)
}

output "gpu_vllm_ecr_repository_url" {
  value = try(module.gpu_inference[0].vllm_ecr_repository_url, null)
}

output "gpu_weights_sync_ecr_repository_url" {
  value = try(module.gpu_inference[0].weights_sync_ecr_repository_url, null)
}

output "gpu_cluster_name" {
  value = try(module.gpu_inference[0].cluster_name, null)
}

output "gpu_service_name" {
  value = try(module.gpu_inference[0].service_name, null)
}

output "gpu_autoscaling_group_name" {
  value = try(module.gpu_inference[0].autoscaling_group_name, null)
}

output "gpu_log_group_name" {
  value = try(module.gpu_inference[0].log_group_name, null)
}

output "gpu_schedule" {
  value = try(module.gpu_inference[0].schedule, null)
}


# --- Phase 4: RAG and the agent ---

output "kb_bucket" {
  description = "Upload knowledge-base documents here (make kb-upload)."
  value       = try(module.rag_ingestion[0].bucket_name, null)
}

output "ingestion_function_name" {
  description = "RAG ingestion Lambda."
  value       = try(module.rag_ingestion[0].function_name, null)
}

output "ingestion_log_group_name" {
  description = "RAG ingestion logs (one JSON line per document)."
  value       = try(module.rag_ingestion[0].log_group_name, null)
}

output "mock_tools_function_prefix" {
  description = "Tool functions: <prefix><tool-name>, one IAM role each."
  value       = try(module.mock_tools[0].function_name_prefix, null)
}

output "mock_tools_function_names" {
  description = "Tool name -> function name."
  value       = try(module.mock_tools[0].function_names, null)
}

output "db_bootstrap_function_name" {
  description = "Creates databases, schema and the IAM-auth Postgres users."
  value       = try(module.rag_ingestion[0].bootstrap_function_name, null)
}

output "agent_ecr_repository_url" {
  description = "Agent image repository (push linux/arm64)."
  value       = try(module.agent[0].ecr_repository_url, null)
}

output "agent_url" {
  description = "Internal URL of the agent on Fargate."
  value       = try(module.agent[0].service_url, null)
}

output "agent_cluster_name" {
  description = "ECS cluster of the Fargate agent."
  value       = try(module.agent[0].cluster_name, null)
}

output "agent_service_name" {
  description = "ECS service of the Fargate agent."
  value       = try(module.agent[0].service_name, null)
}

output "agent_log_group_name" {
  description = "Fargate agent logs."
  value       = try(module.agent[0].log_group_name, null)
}

output "agent_key_secret_name" {
  description = "Secrets Manager name of the agent's LiteLLM key (created by make gateway-tenants)."
  value       = local.agent_key_secret_name
}

output "agentcore_runtime_arn" {
  description = "AgentCore Runtime ARN of the agent."
  value       = try(module.agentcore[0].runtime_arn, null)
}

output "agentcore_runtime_id" {
  description = "AgentCore Runtime ID (logs: /aws/bedrock-agentcore/runtimes/<id>-DEFAULT)."
  value       = try(module.agentcore[0].runtime_id, null)
}

output "agentcore_gateway_url" {
  description = "MCP URL of the AgentCore Gateway with the support tools."
  value       = try(module.agentcore[0].gateway_url, null)
}

output "agentcore_gateway_id" {
  description = "AgentCore Gateway ID."
  value       = try(module.agentcore[0].gateway_id, null)
}


# --- Phase 5: security ---

output "kms_key_arn" {
  description = "Platform KMS key."
  value       = module.security.kms_key_arn
}

output "audit_bucket" {
  description = "CloudTrail (cloudtrail/) and Bedrock invocation logs (bedrock/)."
  value       = module.security.audit_bucket_name
}

output "cloudtrail_name" {
  description = "CloudTrail trail."
  value       = module.security.trail_name
}

output "guardduty_detector_id" {
  description = "GuardDuty detector (null if an existing one is used)."
  value       = module.security.guardduty_detector_id
}

output "cognito_user_pool_id" {
  description = "Cognito user pool."
  value       = module.cognito.user_pool_id
}

output "cognito_client_id" {
  description = "Cognito app client (audience of ID tokens)."
  value       = module.cognito.client_id
}

output "cognito_login_url" {
  description = "Managed login page."
  value       = module.cognito.login_url
}

output "api_url" {
  description = "Public HTTPS URL: POST /agent/invocations and /v1/chat with Authorization: Bearer <Cognito ID token>."
  value       = module.api_edge.api_url
}

output "api_access_log_group" {
  description = "API Gateway access logs."
  value       = module.api_edge.access_log_group_name
}

output "waf_web_acl_name" {
  description = "WAF web ACL on the internal ALBs."
  value       = module.waf.web_acl_name
}

output "waf_log_group" {
  description = "WAF logs."
  value       = module.waf.log_group_name
}

output "guardrail_id" {
  description = "Bedrock guardrail ID."
  value       = module.guardrail.guardrail_id
}

output "guardrail_version" {
  description = "Guardrail version pinned in the gateway."
  value       = module.guardrail.guardrail_version
}


# --- Phase 6: cost ---

output "cost_dashboard_url" {
  description = "Per-tenant cost dashboard (CloudWatch)."
  value       = module.cost_dashboard.dashboard_url
}

output "cost_dashboard_name" {
  value = module.cost_dashboard.dashboard_name
}

output "cost_metrics_namespace" {
  value = module.cost_dashboard.namespace
}


# --- Phase 7: observability, evals, load test ---

output "otel_collector_repository_url" {
  value = aws_ecr_repository.otel_collector.repository_url
}

output "tracing_enabled" {
  value = local.otel_collector_image != null
}

output "xray_traces_url" {
  description = "X-Ray traces in the CloudWatch console."
  value       = "https://${data.aws_region.current.region}.console.aws.amazon.com/cloudwatch/home?region=${data.aws_region.current.region}#xray:traces/query"
}

output "ops_dashboard_url" {
  value = module.observability.dashboard_url
}

output "ops_dashboard_name" {
  value = module.observability.dashboard_name
}

output "alarm_topic_arn" {
  value = module.observability.alarm_topic_arn
}

output "alarm_names" {
  value = module.observability.alarm_names
}

output "loadtest" {
  description = "What scripts/run_loadtest.sh needs to start the k6 task."
  value = {
    cluster           = module.gateway.cluster_name
    task_family       = module.loadtest.task_definition_family
    subnets           = module.network.private_subnet_ids
    security_group_id = module.loadtest.security_group_id
    log_group         = module.loadtest.log_group_name
    repository_url    = module.loadtest.repository_url
    target_url        = module.gateway.service_url
    service           = module.gateway.service_name
  }
}
