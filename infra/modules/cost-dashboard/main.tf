################################################################################
# Cost dashboard (Phase 6)
#
# The gateway's cost_logger.py writes one JSON line per model call ({"event":"llm_cost", "tenant", "model_group",
# tokens, model/guardrail/total cost, latency, cache hit}). Metric filters turn those lines into CloudWatch
# metrics per tenant and per model (no extra code or agent), and a dashboard charts them next to Logs Insights
# tables for the exact numbers. Optional alarms fire when a tenant's daily cost passes its budget share.
################################################################################

data "aws_region" "current" {}

locals {
  tags    = merge(var.tags, { "terraform-module" = "cost-dashboard" })
  region  = data.aws_region.current.region
  pattern = "{ $.event = \"llm_cost\" }"

  # name => value field; each is published per tenant, per model and as a total
  measures = {
    Requests         = "1"
    CostUSD          = "$.total_cost_usd"
    ModelCostUSD     = "$.model_cost_usd"
    GuardrailCostUSD = "$.guardrail_cost_usd"
    PromptTokens     = "$.prompt_tokens"
    CompletionTokens = "$.completion_tokens"
    CacheHits        = "$.cache_hit_n"
    Errors           = "$.error_n"
  }
  splits = {
    tenant = { Tenant = "$.tenant" }
    model  = { Model = "$.model_group" }
    total  = null
  }
  filters = merge([
    for split, dims in local.splits : {
      for measure, value in local.measures : "${split}-${measure}" => { measure = measure, value = value, dims = dims }
    }
  ]...)

  lg = var.log_group_name
  q_by_tenant = join(" | ", [
    "SOURCE '${local.lg}'",
    "filter event = 'llm_cost'",
    "stats count(*) as requests, sum(prompt_tokens) as input_tokens, sum(completion_tokens) as output_tokens, sum(model_cost_usd) as model_usd, sum(guardrail_cost_usd) as guardrail_usd, sum(total_cost_usd) as total_usd, 1000 * avg(total_cost_usd) as usd_per_1k_requests, 100 * sum(cache_hit_n) / count(*) as cache_hit_pct, sum(error_n) as errors by tenant",
    "sort total_usd desc",
  ])
  q_by_tenant_model = join(" | ", [
    "SOURCE '${local.lg}'",
    "filter event = 'llm_cost'",
    "stats count(*) as requests, avg(prompt_tokens) as avg_in, avg(completion_tokens) as avg_out, sum(total_cost_usd) as total_usd, 1000 * avg(total_cost_usd) as usd_per_1k_requests by tenant, model_group, deployment",
    "sort total_usd desc",
  ])
  q_by_key = join(" | ", [
    "SOURCE '${local.lg}'",
    "filter event = 'llm_cost'",
    "stats count(*) as requests, sum(total_tokens) as tokens, sum(total_cost_usd) as total_usd by tenant, key_alias",
    "sort total_usd desc",
    "limit 20",
  ])
  q_latency = join(" | ", [
    "SOURCE '${local.lg}'",
    "filter event = 'llm_cost' and cache_hit_n = 0",
    "stats count(*) as requests, pct(latency_ms, 50) as p50_ms, pct(latency_ms, 95) as p95_ms, avg(ttft_ms) as avg_ttft_ms, sum(error_n) as errors by model_group, deployment",
    "sort requests desc",
  ])

  search = { for m in keys(local.measures) : m => {
    tenant = "SEARCH('{${var.namespace},Tenant} MetricName=\"${m}\"', 'Sum', 3600)"
    model  = "SEARCH('{${var.namespace},Model} MetricName=\"${m}\"', 'Sum', 3600)"
  } }

  timeseries = [
    { title = "Cost per tenant (USD per hour)", expr = local.search["CostUSD"].tenant, x = 0, y = 2 },
    { title = "Requests per tenant (per hour)", expr = local.search["Requests"].tenant, x = 8, y = 2 },
    { title = "Cost per model (USD per hour)", expr = local.search["CostUSD"].model, x = 16, y = 2 },
    { title = "Input tokens per tenant (per hour)", expr = local.search["PromptTokens"].tenant, x = 0, y = 8 },
    { title = "Output tokens per tenant (per hour)", expr = local.search["CompletionTokens"].tenant, x = 8, y = 8 },
  ]
  tables = [
    { title = "Cost by tenant", query = local.q_by_tenant, height = 6 },
    { title = "Cost by tenant and model (deployment actually used, incl. fallbacks)", query = local.q_by_tenant_model, height = 7 },
    { title = "Top 20 keys by cost", query = local.q_by_key, height = 7 },
    { title = "Latency and errors per model (cache misses)", query = local.q_latency, height = 6 },
  ]

  widgets = concat(
    [{
      type   = "text"
      x      = 0
      y      = 0
      width  = 24
      height = 2
      properties = {
        markdown = join("\n", [
          "## LLM cost per tenant (${var.name})",
          "From `llm_cost` lines of the gateway (`gateway/cost_logger.py`): model tokens at list price (chargeback rate for vLLM) plus the Bedrock guardrail (two checks per call). Charts are hourly sums; tables cover the dashboard's time range. Budgets are enforced by LiteLLM (`make gateway-spend`); prices: `gateway/config.yaml` model_info.",
        ])
      }
    }],
    [for w in local.timeseries : {
      type   = "metric"
      x      = w.x
      y      = w.y
      width  = 8
      height = 6
      properties = {
        title   = w.title
        region  = local.region
        view    = "timeSeries"
        stacked = true
        period  = 3600
        metrics = [[{ expression = w.expr, id = "e1", label = "" }]]
        yAxis   = { left = { min = 0 } }
      }
    }],
    [{
      type   = "metric"
      x      = 16
      y      = 8
      width  = 8
      height = 6
      properties = {
        title                = "Total in the time range: model vs guardrail (USD)"
        region               = local.region
        view                 = "singleValue"
        stat                 = "Sum"
        period               = 2592000
        setPeriodToTimeRange = true
        metrics = [
          [var.namespace, "ModelCostUSD", { label = "model tokens" }],
          [var.namespace, "GuardrailCostUSD", { label = "guardrail" }],
          [var.namespace, "CostUSD", { label = "total" }],
          [var.namespace, "Requests", { label = "requests" }],
        ]
      }
    }],
    [for i, q in local.tables : {
      type   = "log"
      x      = 0
      y      = 14 + i * 7
      width  = 24
      height = q.height
      properties = {
        title  = q.title
        region = local.region
        view   = "table"
        query  = q.query
      }
    }],
  )
}

resource "aws_cloudwatch_log_metric_filter" "this" {
  for_each = local.filters

  name           = "${var.name}-${each.key}"
  log_group_name = var.log_group_name
  pattern        = local.pattern

  metric_transformation {
    namespace  = var.namespace
    name       = each.value.measure
    value      = each.value.value
    dimensions = each.value.dims
  }
}

resource "aws_cloudwatch_dashboard" "this" {
  dashboard_name = var.name
  dashboard_body = jsonencode({ widgets = local.widgets })
}

# Daily cost per tenant above 1/30 of its monthly budget: an early warning before LiteLLM starts refusing calls.
resource "aws_cloudwatch_metric_alarm" "tenant_daily_cost" {
  for_each = var.tenant_monthly_budgets_usd

  alarm_name          = "${var.name}-${each.key}-daily-cost"
  alarm_description   = "Tenant ${each.key}: LLM cost today is above 1/30 of its ${each.value} USD monthly budget (gateway llm_cost logs)."
  namespace           = var.namespace
  metric_name         = "CostUSD"
  dimensions          = { Tenant = each.key }
  statistic           = "Sum"
  period              = 86400
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = each.value / 30
  treat_missing_data  = "notBreaching"
  alarm_actions       = var.alarm_topic_arn == null ? [] : [var.alarm_topic_arn]
  ok_actions          = var.alarm_topic_arn == null ? [] : [var.alarm_topic_arn]
  tags                = local.tags

  depends_on = [aws_cloudwatch_log_metric_filter.this]
}
