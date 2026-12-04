################################################################################
# Phase 5: Security
#
#   KMS key ............ secrets, log groups, audit bucket, docs bucket, tool tables
#   audit .............. CloudTrail (multi-region, validated, KMS) + Bedrock invocation logs -> S3 (SSE-KMS)
#   GuardDuty .......... detector + S3 / RDS login / Lambda network protection
#   Cognito ............ staff sign-in; groups "agents" and "approvers"
#   API Gateway ........ public HTTPS, JWT authorizer, VPC link -> internal ALBs (agent, API)
#   WAF ................ managed rules + per-client rate limit on those ALBs
#   Bedrock Guardrail .. applied by LiteLLM to every model call (input + output), PII anonymized/blocked
# Tool roles, tool argument validation and IAM database auth are in phase4.tf / the tool modules.
################################################################################

module "security" {
  source = "../modules/security-baseline"

  name                       = "llm-${var.environment}"
  force_destroy_audit_bucket = local.force_delete # dev only: production keeps audit logs
  data_event_bucket_arns     = var.enable_agent ? ["arn:${data.aws_partition.current.partition}:s3:::${module.rag_ingestion[0].bucket_name}"] : []
  create_guardduty_detector  = var.create_guardduty_detector
  manage_invocation_logging  = var.manage_bedrock_invocation_logging
  key_deletion_window_days   = var.protect_data ? 30 : 7
  audit_retention_days       = var.log_retention_days.audit_days
}

################################################################################
# Identity: Cognito
################################################################################

module "cognito" {
  source = "../modules/cognito"

  name                = "llm-${var.environment}"
  domain_prefix       = "llm-platform-${var.environment}-${data.aws_caller_identity.current.account_id}"
  deletion_protection = var.protect_data
}

# The pool's public signing keys, read once at deploy time and given to the agent, so it can verify tokens
# itself without internet access from the VPC. (Cognito doesn't rotate them; re-apply if you add a key.)
data "http" "cognito_jwks" {
  url = module.cognito.jwks_url

  lifecycle {
    postcondition {
      condition     = self.status_code == 200 && can(jsondecode(self.response_body).keys)
      error_message = "Could not read the Cognito JWKS from ${module.cognito.jwks_url}."
    }
  }
}

################################################################################
# Front door: API Gateway (Cognito JWT) -> VPC link -> internal ALBs
################################################################################

module "api_edge" {
  source = "../modules/api-edge"

  name        = "llm-${var.environment}"
  vpc_id      = module.network.vpc_id
  subnet_ids  = module.network.private_subnet_ids
  issuer      = module.cognito.issuer
  client_id   = module.cognito.client_id
  kms_key_arn = module.security.kms_key_arn

  log_retention_days = var.log_retention_days.edge

  backends = merge(
    {
      api = {
        listener_arn          = module.llm_service.listener_arn
        alb_security_group_id = module.llm_service.alb_security_group_id
        port                  = 80
      }
    },
    var.enable_agent ? {
      agent = {
        listener_arn          = module.agent[0].listener_arn
        alb_security_group_id = module.agent[0].alb_security_group_id
        port                  = 80
      }
    } : {},
  )

  routes = merge(
    {
      "/v1/chat" = { method = "POST", backend = "api" }
    },
    var.enable_agent ? {
      "/agent/invocations" = { method = "POST", backend = "agent", backend_path = "/invocations" }
      "/agent/ping"        = { method = "GET", backend = "agent", backend_path = "/ping", public = true }
    } : {},
  )
}

module "waf" {
  source = "../modules/waf"

  name               = "llm-${var.environment}"
  kms_key_arn        = module.security.kms_key_arn
  log_retention_days = var.log_retention_days.edge
  resource_arns = merge(
    { api = module.llm_service.alb_arn },
    var.enable_agent ? { agent = module.agent[0].alb_arn } : {},
  )
}

################################################################################
# Bedrock Guardrail (used by the LiteLLM gateway: gateway/config.yaml "guardrails")
################################################################################

module "guardrail" {
  source = "../modules/guardrail"

  name          = "llm-${var.environment}"
  version_label = "phase5: bulk-customer-data topic narrowed (single-customer order lookups were blocked)"
}
