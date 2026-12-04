################################################################################
# Ops dashboard and alarms (Phase 7)
#
# One dashboard for the request path (front door -> agent -> gateway -> model -> tools -> data) and alarms for
# the failures that matter, each pointing at its runbook in docs/runbooks. Alarms notify an SNS topic
# (KMS-encrypted). Metrics that AWS doesn't publish (LLM call latency per model, guardrail blocks) come from
# log lines through metric filters. Traces for a slow or failed request: X-Ray, by the trace_id in the logs.
################################################################################

data "aws_region" "current" {}

locals {
  tags   = merge(var.tags, { "terraform-module" = "observability" })
  region = data.aws_region.current.region
  rb     = { for k in ["llm-errors", "service-down", "latency-and-capacity", "guardrail-blocks", "agent-tools"] : k => "${var.runbook_base}/${k}.md" }
  t      = var.thresholds
  agent  = var.monitor_agent # plan-time switch: the log group name is unknown until the agent exists
  tools  = slice(var.lambda_function_names, 0, min(10, length(var.lambda_function_names)))
}

################################################################################
# SNS topic for alarms
################################################################################

resource "aws_sns_topic" "alarms" {
  name              = "${var.name}-alarms"
  kms_master_key_id = var.kms_key_arn
  tags              = local.tags
}

resource "aws_sns_topic_subscription" "email" {
  count = var.alarm_email == null ? 0 : 1

  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

################################################################################
# Metrics from logs
################################################################################

resource "aws_cloudwatch_log_metric_filter" "llm_latency_by_model" {
  name           = "${var.name}-llm-latency-by-model"
  log_group_name = var.gateway_log_group_name
  pattern        = "{ $.event = \"llm_cost\" && $.status = \"success\" && $.cache_hit_n = 0 }"

  metric_transformation {
    namespace  = var.namespace
    name       = "LLMLatencyMs"
    value      = "$.latency_ms"
    unit       = "Milliseconds"
    dimensions = { Model = "$.model_group" }
  }
}

resource "aws_cloudwatch_log_metric_filter" "llm_latency" {
  name           = "${var.name}-llm-latency"
  log_group_name = var.gateway_log_group_name
  pattern        = "{ $.event = \"llm_cost\" && $.status = \"success\" && $.cache_hit_n = 0 }"

  metric_transformation {
    namespace = var.namespace
    name      = "LLMLatencyMs"
    value     = "$.latency_ms"
    unit      = "Milliseconds"
  }
}

# Agent log lines are "<time> <LEVEL> <logger> <json>", so plain term patterns, not JSON patterns.
resource "aws_cloudwatch_log_metric_filter" "agent" {
  for_each = local.agent ? {
    AgentTurns           = "\"\\\"caller\\\"\""
    AgentGuardrailBlocks = "\"\\\"guardrail_block\\\"\""
    AgentErrors          = "ERROR"
  } : {}

  name           = "${var.name}-${each.key}"
  log_group_name = var.agent_log_group_name
  pattern        = each.value

  metric_transformation {
    namespace     = var.namespace
    name          = each.key
    value         = "1"
    default_value = 0
  }
}

################################################################################
# Alarms
################################################################################

locals {
  service_alarms = merge([
    for k, s in var.services : {
      "${k}-latency-p95" = {
        description = "${s.title}: p95 response time above ${s.p95_latency_seconds} s for 15 minutes."
        runbook     = local.rb["latency-and-capacity"]
        namespace   = "AWS/ApplicationELB"
        metric      = "TargetResponseTime"
        stat        = "p95"
        period      = 300
        periods     = 3
        dimensions  = { LoadBalancer = s.alb_arn_suffix } # whole ALB: still right after a blue/green switch
        operator    = "GreaterThanThreshold"
        threshold   = s.p95_latency_seconds
        missing     = "notBreaching"
      }
      "${k}-at-max-capacity" = {
        description = "${s.title}: running at its autoscaling maximum (${s.max_capacity} tasks) for 15 minutes."
        runbook     = local.rb["latency-and-capacity"]
        namespace   = "ECS/ContainerInsights"
        metric      = "RunningTaskCount"
        stat        = "Maximum"
        period      = 300
        periods     = 3
        dimensions  = { ClusterName = s.cluster_name, ServiceName = s.service_name }
        operator    = "GreaterThanOrEqualToThreshold"
        threshold   = s.max_capacity
        missing     = "notBreaching"
      }
    }
  ]...)

  other_alarms = merge(
    {
      "llm-errors" = {
        description = "Model calls failing through the gateway: more than ${local.t.llm_errors_5min} in 5 minutes (throttling, provider errors, guardrail blocks, budgets)."
        runbook     = local.rb["llm-errors"]
        namespace   = var.cost_namespace
        metric      = "Errors"
        stat        = "Sum"
        period      = 300
        periods     = 1
        dimensions  = {}
        operator    = "GreaterThanThreshold"
        threshold   = local.t.llm_errors_5min
        missing     = "notBreaching"
      }
      "llm-latency-p95" = {
        description = "Gateway model calls: p95 latency above ${local.t.llm_p95_latency_ms} ms for 15 minutes (cache misses)."
        runbook     = local.rb["latency-and-capacity"]
        namespace   = var.namespace
        metric      = "LLMLatencyMs"
        stat        = "p95"
        period      = 300
        periods     = 3
        dimensions  = {}
        operator    = "GreaterThanThreshold"
        threshold   = local.t.llm_p95_latency_ms
        missing     = "notBreaching"
      }
    },
    { for k, v in {
      "guardrail-blocks" = {
        description = "Agent turns blocked by the Bedrock guardrail: more than ${local.t.guardrail_blocks_15min} in 15 minutes."
        runbook     = local.rb["guardrail-blocks"]
        namespace   = var.namespace
        metric      = "AgentGuardrailBlocks"
        stat        = "Sum"
        period      = 900
        periods     = 1
        dimensions  = {}
        operator    = "GreaterThanThreshold"
        threshold   = local.t.guardrail_blocks_15min
        missing     = "notBreaching"
      }
    } : k => v if local.agent },
    { for k, v in {
      "rds-cpu" = {
        description = "Postgres (gateway keys, RAG, checkpoints): CPU above ${local.t.rds_cpu_percent}% for 15 minutes."
        runbook     = local.rb["service-down"]
        namespace   = "AWS/RDS"
        metric      = "CPUUtilization"
        stat        = "Average"
        period      = 300
        periods     = 3
        dimensions  = { DBInstanceIdentifier = var.rds_instance_id }
        operator    = "GreaterThanThreshold"
        threshold   = local.t.rds_cpu_percent
        missing     = "notBreaching"
      }
      "rds-free-storage" = {
        description = "Postgres: less than ${local.t.rds_free_storage_gb} GB free storage."
        runbook     = local.rb["service-down"]
        namespace   = "AWS/RDS"
        metric      = "FreeStorageSpace"
        stat        = "Minimum"
        period      = 300
        periods     = 1
        dimensions  = { DBInstanceIdentifier = var.rds_instance_id }
        operator    = "LessThanThreshold"
        threshold   = local.t.rds_free_storage_gb * 1073741824
        missing     = "notBreaching"
      }
    } : k => v if var.rds_instance_id != null },
    { for k, v in {
      "edge-5xx" = { # API Gateway; "api-5xx" is the API service (service_5xx), same name would collide
        description = "API Gateway (front door): more than ${local.t.api_5xx_5min} 5xx answers in 5 minutes."
        runbook     = local.rb["service-down"]
        namespace   = "AWS/ApiGateway"
        metric      = "5xx"
        stat        = "Sum"
        period      = 300
        periods     = 1
        dimensions  = { ApiId = var.api_gateway_id }
        operator    = "GreaterThanThreshold"
        threshold   = local.t.api_5xx_5min
        missing     = "notBreaching"
      }
    } : k => v if var.monitor_api_gateway },
  )

  simple_alarms = merge(local.service_alarms, local.other_alarms)
}

resource "aws_cloudwatch_metric_alarm" "simple" {
  for_each = local.simple_alarms

  alarm_name          = "${var.name}-${each.key}"
  alarm_description   = "${each.value.description} Runbook: ${each.value.runbook}"
  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = length(each.value.dimensions) > 0 ? each.value.dimensions : null
  statistic           = startswith(each.value.stat, "p") ? null : each.value.stat
  extended_statistic  = startswith(each.value.stat, "p") ? each.value.stat : null
  period              = each.value.period
  evaluation_periods  = each.value.periods
  datapoints_to_alarm = each.value.periods
  comparison_operator = each.value.operator
  threshold           = each.value.threshold
  treat_missing_data  = each.value.missing
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
  tags                = local.tags

  depends_on = [aws_cloudwatch_log_metric_filter.llm_latency, aws_cloudwatch_log_metric_filter.agent]
}

# No healthy target for 3 minutes. Summed over both target groups of a blue/green service: after a switch the
# idle one is empty by design, and that must not count as "down".
resource "aws_cloudwatch_metric_alarm" "service_unhealthy" {
  for_each = var.services

  alarm_name          = "${var.name}-${each.key}-unhealthy"
  alarm_description   = "${each.value.title}: no healthy target behind the ALB for 3 minutes. Runbook: ${local.rb["service-down"]}"
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
  tags                = local.tags

  metric_query {
    id          = "healthy"
    expression  = each.value.blue_green ? "FILL(tg0, 0) + FILL(tg1, 0)" : "FILL(tg0, 0)"
    label       = "healthy targets"
    return_data = true
  }

  dynamic "metric_query" {
    for_each = merge({ tg0 = each.value.target_group_arn_suffix }, each.value.blue_green ? { tg1 = each.value.alternate_target_group_arn_suffix } : {})
    content {
      id = metric_query.key
      metric {
        namespace   = "AWS/ApplicationELB"
        metric_name = "HealthyHostCount"
        stat        = "Minimum"
        period      = 60
        dimensions  = { TargetGroup = metric_query.value, LoadBalancer = each.value.alb_arn_suffix }
      }
    }
  }
}

# 5xx = target errors + errors the ALB generated itself (502/503/504: no healthy target, timeouts)
resource "aws_cloudwatch_metric_alarm" "service_5xx" {
  for_each = var.services

  alarm_name          = "${var.name}-${each.key}-5xx"
  alarm_description   = "${each.value.title}: more than ${local.t.service_5xx_5min} 5xx answers in 5 minutes. Runbook: ${var.runbook_base}/${each.value.runbook_errors}"
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = local.t.service_5xx_5min
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
  tags                = local.tags

  metric_query {
    id          = "errors"
    expression  = "FILL(target, 0) + FILL(elb, 0)"
    label       = "5xx"
    return_data = true
  }

  dynamic "metric_query" {
    for_each = { target = "HTTPCode_Target_5XX_Count", elb = "HTTPCode_ELB_5XX_Count" }
    content {
      id = metric_query.key
      metric {
        namespace   = "AWS/ApplicationELB"
        metric_name = metric_query.value
        stat        = "Sum"
        period      = 300
        dimensions  = { LoadBalancer = each.value.alb_arn_suffix }
      }
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "tool_errors" {
  count = length(local.tools) > 0 ? 1 : 0

  alarm_name          = "${var.name}-tool-errors"
  alarm_description   = "Tool / ingestion Lambdas raised errors in two 5-minute periods in a row. Runbook: ${local.rb["agent-tools"]}"
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alarms.arn]
  ok_actions          = [aws_sns_topic.alarms.arn]
  tags                = local.tags

  metric_query {
    id          = "errors"
    expression  = join(" + ", [for i, _ in local.tools : "FILL(m${i}, 0)"])
    label       = "Lambda errors"
    return_data = true
  }

  dynamic "metric_query" {
    for_each = { for i, fn in local.tools : "m${i}" => fn }
    content {
      id = metric_query.key
      metric {
        namespace   = "AWS/Lambda"
        metric_name = "Errors"
        stat        = "Sum"
        period      = 300
        dimensions  = { FunctionName = metric_query.value }
      }
    }
  }
}

locals {
  alarm_arns = concat(
    [for a in aws_cloudwatch_metric_alarm.simple : a.arn],
    [for a in aws_cloudwatch_metric_alarm.service_5xx : a.arn],
    [for a in aws_cloudwatch_metric_alarm.service_unhealthy : a.arn],
    [for a in aws_cloudwatch_metric_alarm.tool_errors : a.arn],
  )
}
