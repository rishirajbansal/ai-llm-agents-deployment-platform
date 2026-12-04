output "function_name_prefix" {
  description = "Tool functions are <prefix><tool-name> (TOOLS_FUNCTION_PREFIX for the agent)."
  value       = "${var.name}-"
}

output "function_arns" {
  description = "Tool name -> function ARN."
  value       = { for k, f in aws_lambda_function.tool : k => f.arn }
}

output "function_names" {
  description = "Tool name -> function name."
  value       = { for k, f in aws_lambda_function.tool : k => f.function_name }
}

output "role_arns" {
  description = "Tool name -> IAM role ARN (one per tool)."
  value       = { for k, r in aws_iam_role.tool : k => r.arn }
}

output "search_security_group_id" {
  description = "Security group of search_docs (allowed into the database)."
  value       = aws_security_group.search.id
}

output "tickets_table_name" {
  description = "DynamoDB table holding tickets created by the agent."
  value       = aws_dynamodb_table.tickets.name
}

output "customers_table_name" {
  description = "Customers table."
  value       = aws_dynamodb_table.customers.name
}

output "log_group_names" {
  description = "Tool name -> log group."
  value       = { for k, g in aws_cloudwatch_log_group.tool : k => g.name }
}
