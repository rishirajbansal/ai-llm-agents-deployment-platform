output "dashboard_name" {
  description = "CloudWatch dashboard name."
  value       = aws_cloudwatch_dashboard.this.dashboard_name
}

output "dashboard_url" {
  description = "Console link to the dashboard."
  value       = "https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#dashboards/dashboard/${aws_cloudwatch_dashboard.this.dashboard_name}"
}

output "namespace" {
  description = "CloudWatch namespace of the cost metrics (dimensions: Tenant, Model, or none for totals)."
  value       = var.namespace
}

output "metric_filter_names" {
  description = "Metric filters on the gateway log group."
  value       = sort([for f in aws_cloudwatch_log_metric_filter.this : f.name])
}

output "alarm_names" {
  description = "Per-tenant daily cost alarms."
  value       = [for a in aws_cloudwatch_metric_alarm.tenant_daily_cost : a.alarm_name]
}
