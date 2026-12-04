################################################################################
# Dashboard: one row per hop of the request path
################################################################################

locals {
  xray_url = "https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#xray:service-map/map"
  cost_url = var.cost_dashboard_name == null ? "" : " | [cost per tenant](https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#dashboards/dashboard/${var.cost_dashboard_name})"

  header = [jsonencode({
    type   = "text"
    x      = 0
    y      = 0
    width  = 24
    height = 3
    properties = {
      markdown = join("\n", [
        "## ${var.name}: request path health",
        "Front door (API Gateway + WAF) -> agent (Fargate) -> LiteLLM gateway -> model (Bedrock / vLLM) -> tools (Lambda) -> data (Postgres, Redis). [X-Ray trace map](${local.xray_url})${local.cost_url}",
        "Every alarm names its runbook (`${var.runbook_base}/`): llm-errors, service-down, latency-and-capacity, guardrail-blocks, agent-tools. Find a request's trace with the `trace_id` in the agent and API logs.",
      ])
    }
  })]

  alarm_widget = [jsonencode({
    type   = "alarm"
    x      = 0
    y      = 3
    width  = 24
    height = 4
    properties = {
      title  = "Alarms"
      alarms = local.alarm_arns
    }
  })]

  front = concat(var.api_gateway_id == null ? [] : [
    jsonencode({
      type   = "metric"
      x      = 0
      y      = 7
      width  = 8
      height = 6
      properties = {
        title  = "Front door: API Gateway requests and errors"
        region = local.region
        view   = "timeSeries"
        stat   = "Sum"
        period = 300
        metrics = [
          ["AWS/ApiGateway", "Count", "ApiId", var.api_gateway_id, { label = "requests" }],
          ["AWS/ApiGateway", "4xx", "ApiId", var.api_gateway_id, { label = "4xx" }],
          ["AWS/ApiGateway", "5xx", "ApiId", var.api_gateway_id, { label = "5xx" }],
        ]
      }
    }),
    jsonencode({
      type   = "metric"
      x      = 8
      y      = 7
      width  = 8
      height = 6
      properties = {
        title  = "Front door: latency (ms)"
        region = local.region
        view   = "timeSeries"
        period = 300
        metrics = [
          ["AWS/ApiGateway", "Latency", "ApiId", var.api_gateway_id, { stat = "p50", label = "p50" }],
          ["AWS/ApiGateway", "Latency", "ApiId", var.api_gateway_id, { stat = "p95", label = "p95" }],
        ]
      }
    }),
    ],
    var.waf_web_acl_name == null ? [] : [jsonencode({
      type   = "metric"
      x      = 16
      y      = 7
      width  = 8
      height = 6
      properties = {
        title  = "Front door: WAF allowed vs blocked"
        region = local.region
        view   = "timeSeries"
        stat   = "Sum"
        period = 300
        metrics = [
          ["AWS/WAFV2", "AllowedRequests", "WebACL", var.waf_web_acl_name, "Region", local.region, "Rule", "ALL", { label = "allowed" }],
          ["AWS/WAFV2", "BlockedRequests", "WebACL", var.waf_web_acl_name, "Region", local.region, "Rule", "ALL", { label = "blocked" }],
        ]
      }
    })],
  )

  service_rows = flatten([
    for i, k in sort(keys(var.services)) : [
      jsonencode({
        type   = "metric"
        x      = 0
        y      = 13 + i * 6
        width  = 8
        height = 6
        properties = {
          title  = "${var.services[k].title}: requests and 5xx"
          region = local.region
          view   = "timeSeries"
          stat   = "Sum"
          period = 300
          metrics = [
            ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", var.services[k].alb_arn_suffix, { label = "requests" }],
            ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "LoadBalancer", var.services[k].alb_arn_suffix, { label = "target 5xx" }],
            ["AWS/ApplicationELB", "HTTPCode_ELB_5XX_Count", "LoadBalancer", var.services[k].alb_arn_suffix, { label = "ALB 5xx" }],
          ]
        }
      }),
      jsonencode({
        type   = "metric"
        x      = 8
        y      = 13 + i * 6
        width  = 8
        height = 6
        properties = {
          title  = "${var.services[k].title}: response time (s)"
          region = local.region
          view   = "timeSeries"
          period = 300
          metrics = [
            ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", var.services[k].alb_arn_suffix, { stat = "p50", label = "p50" }],
            ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", var.services[k].alb_arn_suffix, { stat = "p95", label = "p95" }],
          ]
          annotations = { horizontal = [{ label = "SLO p95", value = var.services[k].p95_latency_seconds }] }
        }
      }),
      jsonencode({
        type   = "metric"
        x      = 16
        y      = 13 + i * 6
        width  = 8
        height = 6
        properties = {
          title  = "${var.services[k].title}: CPU / memory (%) and tasks"
          region = local.region
          view   = "timeSeries"
          period = 300
          metrics = [
            ["AWS/ECS", "CPUUtilization", "ClusterName", var.services[k].cluster_name, "ServiceName", var.services[k].service_name, { stat = "Average", label = "CPU %" }],
            ["AWS/ECS", "MemoryUtilization", "ClusterName", var.services[k].cluster_name, "ServiceName", var.services[k].service_name, { stat = "Average", label = "memory %" }],
            ["ECS/ContainerInsights", "RunningTaskCount", "ClusterName", var.services[k].cluster_name, "ServiceName", var.services[k].service_name, { stat = "Maximum", label = "tasks", yAxis = "right" }],
          ]
          annotations = { horizontal = [{ label = "max tasks", value = var.services[k].max_capacity, yAxis = "right" }] }
        }
      }),
    ]
  ])

  y_llm = 13 + length(var.services) * 6

  llm_row = concat(
    [
      jsonencode({
        type   = "metric"
        x      = 0
        y      = local.y_llm
        width  = 8
        height = 6
        properties = {
          title       = "Model calls: p95 latency by alias (ms, cache misses)"
          region      = local.region
          view        = "timeSeries"
          period      = 300
          metrics     = [[{ expression = "SEARCH('{${var.namespace},Model} MetricName=\"LLMLatencyMs\"', 'p95', 300)", id = "e1", label = "" }]]
          annotations = { horizontal = [{ label = "alarm", value = local.t.llm_p95_latency_ms }] }
        }
      }),
      jsonencode({
        type   = "metric"
        x      = 8
        y      = local.y_llm
        width  = 8
        height = 6
        properties = {
          title  = "Model calls: requests and errors (gateway)"
          region = local.region
          view   = "timeSeries"
          stat   = "Sum"
          period = 300
          metrics = [
            [var.cost_namespace, "Requests", { label = "calls" }],
            [var.cost_namespace, "Errors", { label = "failed" }],
            [var.cost_namespace, "CacheHits", { label = "cache hits" }],
          ]
        }
      }),
    ],
    local.agent ? [jsonencode({
      type   = "metric"
      x      = 16
      y      = local.y_llm
      width  = 8
      height = 6
      properties = {
        title  = "Agent turns, guardrail blocks, errors (Fargate)"
        region = local.region
        view   = "timeSeries"
        stat   = "Sum"
        period = 300
        metrics = [
          [var.namespace, "AgentTurns", { label = "turns" }],
          [var.namespace, "AgentGuardrailBlocks", { label = "blocked" }],
          [var.namespace, "AgentErrors", { label = "error log lines" }],
        ]
      }
    })] : [],
  )

  y_data = local.y_llm + 6

  data_row = concat(
    length(local.tools) == 0 ? [] : [
      jsonencode({
        type   = "metric"
        x      = 0
        y      = local.y_data
        width  = 8
        height = 6
        properties = {
          title  = "Tools: Lambda errors and throttles"
          region = local.region
          view   = "timeSeries"
          stat   = "Sum"
          period = 300
          metrics = concat(
            [for fn in local.tools : ["AWS/Lambda", "Errors", "FunctionName", fn, { label = "${fn} errors" }]],
            [for fn in local.tools : ["AWS/Lambda", "Throttles", "FunctionName", fn, { label = "${fn} throttles", visible = false }]],
          )
        }
      }),
      jsonencode({
        type   = "metric"
        x      = 8
        y      = local.y_data
        width  = 8
        height = 6
        properties = {
          title   = "Tools: Lambda duration p95 (ms)"
          region  = local.region
          view    = "timeSeries"
          stat    = "p95"
          period  = 300
          metrics = [for fn in local.tools : ["AWS/Lambda", "Duration", "FunctionName", fn, { label = fn }]]
        }
      }),
    ],
    var.rds_instance_id == null ? [] : [jsonencode({
      type   = "metric"
      x      = 16
      y      = local.y_data
      width  = 8
      height = 6
      properties = {
        title  = "Data: Postgres CPU %, connections; Redis CPU %"
        region = local.region
        view   = "timeSeries"
        period = 300
        metrics = concat(
          [
            ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", var.rds_instance_id, { stat = "Average", label = "Postgres CPU %" }],
            ["AWS/RDS", "DatabaseConnections", "DBInstanceIdentifier", var.rds_instance_id, { stat = "Maximum", label = "Postgres connections", yAxis = "right" }],
          ],
          [for id in compact([var.redis_cluster_id]) : ["AWS/ElastiCache", "EngineCPUUtilization", "CacheClusterId", id, { stat = "Average", label = "Redis CPU %" }]],
        )
      }
    })],
  )

  y_logs      = local.y_data + 6
  log_sources = join(" | ", [for lg in compact([var.gateway_log_group_name, var.agent_log_group_name]) : "SOURCE '${lg}'"])

  logs_row = concat(
    local.agent ? [jsonencode({
      type   = "log"
      x      = 0
      y      = local.y_logs
      width  = 24
      height = 6
      properties = {
        title  = "Slowest agent turns (copy trace_id into X-Ray)"
        region = local.region
        view   = "table"
        query  = "SOURCE '${var.agent_log_group_name}' | filter @message like /\"trace_id\"/ | parse @message /\"status\": \"(?<status>[^\"]+)\".*\"seconds\": (?<seconds>[0-9.]+), \"trace_id\": \"?(?<trace_id>[^\",}]*)/ | sort seconds desc | limit 20"
      }
    })] : [],
    [jsonencode({
      type   = "log"
      x      = 0
      y      = local.y_logs + 6
      width  = 24
      height = 6
      properties = {
        title  = "Recent errors (gateway, agent)"
        region = local.region
        view   = "table"
        query  = "${local.log_sources} | filter @message like /(?i)(error|exception|traceback)/ and @message not like /llm_cost/ | fields @timestamp, @log, @message | sort @timestamp desc | limit 50"
      }
    })],
  )
}

resource "aws_cloudwatch_dashboard" "this" {
  dashboard_name = var.name
  # Widgets are JSON strings: their shapes differ, so lists of them can't be mixed in conditionals as objects.
  dashboard_body = format("{\"widgets\":[%s]}", join(",", concat(
    local.header, local.alarm_widget, local.front, local.service_rows, local.llm_row, local.data_row, local.logs_row,
  )))
}
