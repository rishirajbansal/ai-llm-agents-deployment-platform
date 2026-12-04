# AWS WAF in front of the internal ALBs that API Gateway reaches through its VPC link.
# (HTTP APIs can't have a web ACL themselves; the ALB is the first place WAF can inspect the request.)
#
# Rules, in order:
#   1. rate limit per client IP. Behind API Gateway every request comes from the VPC link's ENIs, so the
#      client IP is taken from X-Forwarded-For (set by API Gateway).
#   2. AWS managed Core rule set (OWASP-style: XSS, LFI/RFI, bad bots, oversized parts)
#   3. AWS managed Known bad inputs (Log4Shell, Java deserialization, ...)
# IP-reputation lists aren't used: they match the connecting IP, which is always the VPC link here.

locals {
  tags = merge(var.tags, { "terraform-module" = "waf" })
  managed = [
    { name = "AWSManagedRulesCommonRuleSet", priority = 20, count_rules = var.common_rules_count_only },
    { name = "AWSManagedRulesKnownBadInputsRuleSet", priority = 30, count_rules = [] },
  ]
}

resource "aws_wafv2_web_acl" "this" {
  name        = var.name
  description = "Managed rules + per-client rate limit for the agent and API ALBs"
  scope       = "REGIONAL"

  default_action {
    allow {}
  }

  rule {
    name     = "rate-limit-per-client"
    priority = 10
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit                 = var.rate_limit_per_5min
        evaluation_window_sec = 300
        aggregate_key_type    = "FORWARDED_IP"
        forwarded_ip_config {
          header_name       = "X-Forwarded-For"
          fallback_behavior = "MATCH" # no header = not from API Gateway: count it against the limit
        }
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${var.name}-rate-limit"
      sampled_requests_enabled   = true
    }
  }

  dynamic "rule" {
    for_each = local.managed
    content {
      name     = rule.value.name
      priority = rule.value.priority
      override_action {
        none {}
      }
      statement {
        managed_rule_group_statement {
          vendor_name = "AWS"
          name        = rule.value.name
          dynamic "rule_action_override" {
            for_each = rule.value.count_rules
            content {
              name = rule_action_override.value
              action_to_use {
                count {}
              }
            }
          }
        }
      }
      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${var.name}-${rule.value.name}"
        sampled_requests_enabled   = true
      }
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = var.name
    sampled_requests_enabled   = true
  }

  tags = local.tags
}

resource "aws_wafv2_web_acl_association" "this" {
  for_each = var.resource_arns

  resource_arn = each.value
  web_acl_arn  = aws_wafv2_web_acl.this.arn
}

resource "aws_cloudwatch_log_group" "waf" {
  name              = "aws-waf-logs-${var.name}" # WAF requires this prefix
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
  tags              = local.tags
}

resource "aws_wafv2_web_acl_logging_configuration" "this" {
  log_destination_configs = [aws_cloudwatch_log_group.waf.arn]
  resource_arn            = aws_wafv2_web_acl.this.arn

  redacted_fields {
    single_header {
      name = "authorization" # never write bearer tokens to logs
    }
  }
}
