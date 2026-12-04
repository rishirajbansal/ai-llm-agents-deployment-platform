# Public HTTPS front door for the internal services, with Cognito login:
#
#   client --HTTPS + Cognito ID token--> API Gateway HTTP API (JWT authorizer, throttling, access logs)
#          --VPC link (private)--> internal ALB --> ECS service
#
# - The JWT authorizer rejects requests without a valid ID token for this app client (issuer + audience).
# - The ALBs stay internal and accept only the VPC link's security group (set on the ecs-service modules).
# - The services verify the token again themselves (defence in depth).
# - Limits of HTTP APIs: 30 s integration timeout, responses are buffered (no SSE streaming through here).

locals {
  tags = merge(var.tags, { "terraform-module" = "api-edge" })
}

resource "aws_security_group" "vpc_link" {
  name_prefix = "${var.name}-vpclink-"
  description = "API Gateway VPC link ENIs"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-vpc-link" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_egress_rule" "to_backends" {
  for_each = var.backends

  security_group_id            = aws_security_group.vpc_link.id
  description                  = "To ${each.key} ALB"
  ip_protocol                  = "tcp"
  from_port                    = each.value.port
  to_port                      = each.value.port
  referenced_security_group_id = each.value.alb_security_group_id
}

resource "aws_apigatewayv2_vpc_link" "this" {
  name               = var.name
  subnet_ids         = var.subnet_ids
  security_group_ids = [aws_security_group.vpc_link.id]
  tags               = local.tags
}

resource "aws_apigatewayv2_api" "this" {
  name          = var.name
  protocol_type = "HTTP"
  description   = "Cognito-protected front door for the agent and the API"
  tags          = local.tags
}

resource "aws_apigatewayv2_authorizer" "cognito" {
  api_id           = aws_apigatewayv2_api.this.id
  name             = "cognito"
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]

  jwt_configuration {
    issuer   = var.issuer
    audience = [var.client_id] # ID tokens carry the app client id in "aud"
  }
}

resource "aws_apigatewayv2_integration" "backend" {
  for_each = var.routes

  api_id                 = aws_apigatewayv2_api.this.id
  integration_type       = "HTTP_PROXY"
  integration_method     = each.value.method
  integration_uri        = var.backends[each.value.backend].listener_arn
  connection_type        = "VPC_LINK"
  connection_id          = aws_apigatewayv2_vpc_link.this.id
  payload_format_version = "1.0"
  timeout_milliseconds   = 30000 # HTTP API maximum

  request_parameters = each.value.backend_path == null ? {} : {
    "overwrite:path" = each.value.backend_path
  }
}

resource "aws_apigatewayv2_route" "this" {
  for_each = var.routes

  api_id             = aws_apigatewayv2_api.this.id
  route_key          = "${each.value.method} ${each.key}"
  target             = "integrations/${aws_apigatewayv2_integration.backend[each.key].id}"
  authorization_type = each.value.public ? "NONE" : "JWT"
  authorizer_id      = each.value.public ? null : aws_apigatewayv2_authorizer.cognito.id
}

resource "aws_cloudwatch_log_group" "access" {
  name              = "/aws/apigateway/${var.name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
  tags              = local.tags
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.this.id
  name        = "$default"
  auto_deploy = true

  default_route_settings {
    throttling_rate_limit  = var.throttle_rate
    throttling_burst_limit = var.throttle_burst
  }

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.access.arn
    format = jsonencode({
      requestId        = "$context.requestId"
      ip               = "$context.identity.sourceIp"
      route            = "$context.routeKey"
      status           = "$context.status"
      latencyMs        = "$context.responseLatency"
      user             = "$context.authorizer.claims.sub"
      authorizerError  = "$context.authorizer.error"
      integrationError = "$context.integrationErrorMessage"
    })
  }

  tags = local.tags
}
