# The same support agent as the Fargate service, hosted on Amazon Bedrock AgentCore Runtime, with its
# customer/order/ticket tools published as MCP tools by AgentCore Gateway.
#
#   caller --SigV4--> AgentCore Runtime (microVM per session, VPC mode) --> LiteLLM gateway (internal ALB)
#                                  |                                    --> RDS (pgvector, checkpoints)
#                                  +--SigV4/MCP--> AgentCore Gateway (VPC endpoint) --> mock-tools Lambda
#
# Runtime and Gateway use IAM on both hops (no Cognito / JWT issuer to run): the runtime role holds
# bedrock-agentcore:InvokeGateway on this gateway only, the gateway role holds lambda:InvokeFunction.

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  region       = data.aws_region.current.region
  account      = data.aws_caller_identity.current.account_id
  partition    = data.aws_partition.current.partition
  runtime_name = replace(var.name, "-", "_")
  tags         = merge(var.tags, { "terraform-module" = "agentcore" })

  # Tool schemas the Gateway publishes. Names and arguments match services/mock-tools/handler.py.
  # One target per tool: target names can't contain "_", so the MCP name becomes e.g. "get-customer___get_customer";
  # the agent maps names back by the part after "___".
  tools = {
    search_docs = {
      description = "Search the support knowledge base (policies, troubleshooting, product docs)."
      properties = {
        query = { type = "string", description = "Question or keywords, 3-500 characters", required = true }
        k     = { type = "integer", description = "Number of passages, 1-8", required = false }
      }
    }
    get_customer = {
      description = "Look up a customer by customer_id (e.g. C0007) or by e-mail address."
      properties = {
        customer_id = { type = "string", description = "Customer ID such as C0007", required = false }
        email       = { type = "string", description = "Customer e-mail address", required = false }
      }
    }
    get_orders = {
      description = "List a customer's orders, newest first, optionally filtered by status."
      properties = {
        customer_id = { type = "string", description = "Customer ID such as C0007", required = true }
        status      = { type = "string", description = "processing, shipped, delivered, returned or cancelled", required = false }
      }
    }
    get_tickets = {
      description = "List a customer's support tickets."
      properties = {
        customer_id = { type = "string", description = "Customer ID such as C0007", required = true }
      }
    }
    create_ticket = {
      description = "Create a support ticket. Only called by the agent after a human approved the draft."
      properties = {
        customer_id     = { type = "string", description = "Customer ID", required = true }
        subject         = { type = "string", description = "Short subject", required = true }
        body            = { type = "string", description = "Problem description and context", required = true }
        priority        = { type = "string", description = "low, normal, high or urgent", required = false }
        order_id        = { type = "string", description = "Related order ID, if any", required = false }
        idempotency_key = { type = "string", description = "Same key returns the same ticket instead of a duplicate", required = true }
        approved_by     = { type = "string", description = "Approver identity (e-mail or service:<name>)", required = true }
      }
    }
  }
}

data "aws_iam_policy_document" "assume_agentcore" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["bedrock-agentcore.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${local.partition}:bedrock-agentcore:${local.region}:${local.account}:*"]
    }
  }
}

################################################################################
# Gateway: mock-tools Lambda as MCP tools
################################################################################

resource "aws_iam_role" "gateway" {
  name_prefix        = "${var.name}-gw-"
  assume_role_policy = data.aws_iam_policy_document.assume_agentcore.json
  tags               = local.tags
}

data "aws_iam_policy_document" "gateway" {
  statement {
    sid       = "InvokeTools"
    actions   = ["lambda:InvokeFunction"]
    resources = values(var.tools_function_arns) # one function (and role) per tool
  }
}

resource "aws_iam_role_policy" "gateway" {
  name   = "invoke-tools"
  role   = aws_iam_role.gateway.id
  policy = data.aws_iam_policy_document.gateway.json
}

resource "aws_bedrockagentcore_gateway" "this" {
  name            = "${var.name}-tools"
  description     = "Support tools (mock customers, orders, tickets) for the support agent"
  role_arn        = aws_iam_role.gateway.arn
  protocol_type   = "MCP"
  authorizer_type = "AWS_IAM" # callers sign with SigV4; access = IAM policy with bedrock-agentcore:InvokeGateway
  tags            = local.tags
}

resource "aws_bedrockagentcore_gateway_target" "tools" {
  for_each = local.tools

  gateway_identifier = aws_bedrockagentcore_gateway.this.gateway_id
  name               = replace(each.key, "_", "-")
  description        = each.value.description

  credential_provider_configuration {
    gateway_iam_role {}
  }

  target_configuration {
    mcp {
      lambda {
        lambda_arn = var.tools_function_arns[each.key]
        tool_schema {
          inline_payload {
            name        = each.key
            description = each.value.description
            input_schema {
              type = "object"
              dynamic "property" {
                for_each = each.value.properties
                content {
                  name        = property.key
                  type        = property.value.type
                  description = property.value.description
                  required    = property.value.required
                }
              }
            }
          }
        }
      }
    }
  }

  depends_on = [aws_iam_role_policy.gateway]
}

################################################################################
# Runtime
################################################################################

resource "aws_security_group" "runtime" {
  name_prefix = "${var.name}-runtime-"
  description = "AgentCore Runtime ENIs of the support agent"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-agentcore-runtime" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_egress_rule" "runtime_to_endpoints" {
  security_group_id            = aws_security_group.runtime.id
  description                  = "HTTPS to VPC endpoints (Bedrock, Secrets Manager, AgentCore Gateway)"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = var.endpoint_security_group_id
}

# Without this the runtime is READY but every session fails with "Failed to pull image ... starport-layer-bucket":
# ECR image layers are downloaded from S3, through the S3 gateway endpoint, with this security group.
resource "aws_vpc_security_group_egress_rule" "runtime_to_s3" {
  security_group_id = aws_security_group.runtime.id
  description       = "HTTPS to the S3 gateway endpoint (ECR image layers)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = var.s3_prefix_list_id
}

resource "aws_vpc_security_group_egress_rule" "runtime_to_llm_gateway" {
  security_group_id            = aws_security_group.runtime.id
  description                  = "LiteLLM gateway (internal ALB)"
  ip_protocol                  = "tcp"
  from_port                    = var.llm_gateway.port
  to_port                      = var.llm_gateway.port
  referenced_security_group_id = var.llm_gateway.security_group_id
}

resource "aws_vpc_security_group_egress_rule" "runtime_to_db" {
  security_group_id            = aws_security_group.runtime.id
  description                  = "PostgreSQL"
  ip_protocol                  = "tcp"
  from_port                    = var.database.port
  to_port                      = var.database.port
  referenced_security_group_id = var.database.security_group_id
}

resource "aws_iam_role" "runtime" {
  name_prefix        = "${var.name}-rt-"
  assume_role_policy = data.aws_iam_policy_document.assume_agentcore.json
  tags               = local.tags
}

data "aws_iam_policy_document" "runtime" {
  statement {
    sid       = "PullImage"
    actions   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"]
    resources = [var.ecr_repository_arn]
  }
  statement {
    sid       = "EcrToken"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }
  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
    resources = ["arn:${local.partition}:logs:${local.region}:${local.account}:log-group:/aws/bedrock-agentcore/runtimes/*"]
  }
  statement {
    sid       = "DescribeLogGroups"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["arn:${local.partition}:logs:${local.region}:${local.account}:log-group:*"]
  }
  statement {
    sid       = "Metrics"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = ["bedrock-agentcore"]
    }
  }
  statement {
    sid       = "Traces"
    actions   = ["xray:PutTraceSegments", "xray:PutTelemetryRecords", "xray:GetSamplingRules", "xray:GetSamplingTargets"]
    resources = ["*"]
  }
  statement {
    sid     = "WorkloadIdentity"
    actions = ["bedrock-agentcore:GetWorkloadAccessToken", "bedrock-agentcore:GetWorkloadAccessTokenForJWT", "bedrock-agentcore:GetWorkloadAccessTokenForUserId"]
    resources = [
      "arn:${local.partition}:bedrock-agentcore:${local.region}:${local.account}:workload-identity-directory/default",
      "arn:${local.partition}:bedrock-agentcore:${local.region}:${local.account}:workload-identity-directory/default/workload-identity/${local.runtime_name}-*",
    ]
  }
  # --- what the agent itself does ---
  statement {
    sid       = "CallTools"
    actions   = ["bedrock-agentcore:InvokeGateway"]
    resources = [aws_bedrockagentcore_gateway.this.gateway_arn]
  }
  statement {
    sid       = "CheckpointDbLogin"
    actions   = ["rds-db:connect"] # IAM auth as agent_app: no database password in the runtime
    resources = ["arn:${local.partition}:rds-db:${local.region}:${local.account}:dbuser:${var.database.resource_id}/agent_app"]
  }
  statement {
    sid       = "TenantKey"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:${local.partition}:secretsmanager:${local.region}:${local.account}:secret:${var.gateway_key_secret_name}-*"]
  }
}

resource "aws_iam_role_policy" "runtime" {
  name   = "agent-runtime"
  role   = aws_iam_role.runtime.id
  policy = data.aws_iam_policy_document.runtime.json
}

resource "aws_bedrockagentcore_agent_runtime" "this" {
  agent_runtime_name = local.runtime_name
  description        = "LangGraph support agent (same image as the Fargate service)"
  role_arn           = aws_iam_role.runtime.arn

  agent_runtime_artifact {
    container_configuration {
      container_uri = var.container_uri
    }
  }

  network_configuration {
    network_mode = "VPC"
    network_mode_config {
      subnets         = var.subnet_ids
      security_groups = [aws_security_group.runtime.id]
    }
  }

  protocol_configuration {
    server_protocol = "HTTP" # /invocations + /ping on 8080
  }

  lifecycle_configuration {
    idle_runtime_session_timeout = var.idle_session_timeout
    max_lifetime                 = var.max_session_lifetime
  }

  environment_variables = {
    AGENT_HOSTING          = "agentcore"
    AWS_DEFAULT_REGION     = local.region
    LOG_LEVEL              = var.log_level
    GATEWAY_URL            = var.llm_gateway.url
    GATEWAY_API_KEY_SECRET = var.gateway_key_secret_name
    AGENT_MODEL            = var.agent_model
    TOOL_BACKEND           = "gateway"
    MCP_GATEWAY_URL        = aws_bedrockagentcore_gateway.this.gateway_url
    AUTH_MODE              = "iam" # callers are authenticated by AgentCore (SigV4)
    DATABASE_HOST          = var.database.host
    DATABASE_PORT          = tostring(var.database.port)
    DATABASE_USER          = "agent_app"
    DATABASE_IAM_AUTH      = "true"
    DATABASE_SSLMODE       = "require"
    CHECKPOINT_DB_NAME     = var.checkpoint_db_name
    CHECKPOINTER           = "postgres"
  }

  lifecycle {
    precondition {
      condition     = length(var.subnet_ids) > 0
      error_message = "No private subnet is in an AZ AgentCore Runtime supports (see agentcore_az_ids): add one or set enable_agentcore = false."
    }
  }

  depends_on = [aws_iam_role_policy.runtime, aws_bedrockagentcore_gateway_target.tools]
  tags       = local.tags
}
