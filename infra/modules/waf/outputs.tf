output "web_acl_arn" {
  description = "Web ACL ARN."
  value       = aws_wafv2_web_acl.this.arn
}

output "web_acl_name" {
  description = "Web ACL name."
  value       = aws_wafv2_web_acl.this.name
}

output "log_group_name" {
  description = "WAF logs (blocked and sampled requests)."
  value       = aws_cloudwatch_log_group.waf.name
}
