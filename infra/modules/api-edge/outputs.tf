output "api_url" {
  description = "Public HTTPS base URL."
  value       = aws_apigatewayv2_api.this.api_endpoint
}

output "api_id" {
  description = "HTTP API ID."
  value       = aws_apigatewayv2_api.this.id
}

output "vpc_link_security_group_id" {
  description = "Allow this security group into the backend ALBs."
  value       = aws_security_group.vpc_link.id
}

output "access_log_group_name" {
  description = "Access logs (one JSON line per request, with the caller's Cognito sub)."
  value       = aws_cloudwatch_log_group.access.name
}
