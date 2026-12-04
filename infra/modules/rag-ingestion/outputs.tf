output "bucket_name" {
  description = "Upload documents here (md, txt, html, pdf)."
  value       = aws_s3_bucket.docs.bucket
}

output "function_name" {
  description = "Ingestion Lambda function name."
  value       = aws_lambda_function.this.function_name
}

output "log_group_name" {
  description = "CloudWatch log group of the function (one JSON line per document)."
  value       = aws_cloudwatch_log_group.this.name
}

output "security_group_id" {
  description = "Security group of the function (allowed into the database)."
  value       = aws_security_group.this.id
}

output "bootstrap_function_name" {
  description = "Database bootstrap function (re-run: aws lambda invoke --function-name <name> out.json)."
  value       = aws_lambda_function.bootstrap.function_name
}

output "bootstrap_result" {
  description = "Result of the last bootstrap run."
  value       = aws_lambda_invocation.bootstrap.result
}
