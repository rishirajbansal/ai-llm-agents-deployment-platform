output "dashboard_name" {
  value = aws_cloudwatch_dashboard.this.dashboard_name
}

output "dashboard_url" {
  value = "https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#dashboards/dashboard/${aws_cloudwatch_dashboard.this.dashboard_name}"
}

output "alarm_topic_arn" {
  description = "SNS topic every alarm notifies (subscribe more endpoints here)."
  value       = aws_sns_topic.alarms.arn
}

output "alarm_names" {
  value = sort(concat(
    [for a in aws_cloudwatch_metric_alarm.simple : a.alarm_name],
    [for a in aws_cloudwatch_metric_alarm.service_5xx : a.alarm_name],
    [for a in aws_cloudwatch_metric_alarm.service_unhealthy : a.alarm_name],
    [for a in aws_cloudwatch_metric_alarm.tool_errors : a.alarm_name],
  ))
}

output "namespace" {
  value = var.namespace
}
