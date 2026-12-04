output "ecr_repository_url" {
  description = "Push the app image here."
  value       = aws_ecr_repository.this.repository_url
}

output "ecr_repository_arn" {
  description = "ECR repository ARN (pull permission for other runtimes using the same image)."
  value       = aws_ecr_repository.this.arn
}

output "alb_arn" {
  description = "Internal ALB ARN (e.g. for a WAF association)."
  value       = aws_lb.this.arn
}

output "listener_arn" {
  description = "Listener that forwards to the service (target of an API Gateway VPC link integration)."
  value       = local.listener_arn
}

output "alb_dns_name" {
  description = "Internal ALB DNS name (resolvable only inside the VPC)."
  value       = aws_lb.this.dns_name
}

output "service_url" {
  description = "Base URL of the service, from inside the VPC."
  value       = "${local.https ? "https" : "http"}://${aws_lb.this.dns_name}"
}

output "cluster_name" {
  description = "ECS cluster name."
  value       = aws_ecs_cluster.this.name
}

output "service_name" {
  description = "ECS service name."
  value       = aws_ecs_service.this.name
}

output "task_security_group_id" {
  description = "Security group of the tasks (allow it into databases, caches, etc.)."
  value       = aws_security_group.tasks.id
}

output "alb_security_group_id" {
  description = "Security group of the ALB."
  value       = aws_security_group.alb.id
}

output "task_role_arn" {
  description = "IAM role used by the application code."
  value       = aws_iam_role.task.arn
}

output "log_group_name" {
  description = "CloudWatch log group of the service."
  value       = aws_cloudwatch_log_group.this.name
}

output "bedrock_resource_arns" {
  description = "Model / inference profile ARNs the task role may invoke."
  value       = local.bedrock_resource_arns
}

output "target_group_arn_suffix" {
  description = "Target group ARN suffix (for CloudWatch ALB metrics and alarms)."
  value       = aws_lb_target_group.this.arn_suffix
}

output "alb_arn_suffix" {
  description = "ALB ARN suffix (for CloudWatch ALB metrics and alarms)."
  value       = aws_lb.this.arn_suffix
}

output "max_capacity" {
  description = "Autoscaling maximum (for capacity alarms)."
  value       = var.max_capacity
}

output "alternate_target_group_arn_suffix" {
  description = "BLUE_GREEN: the second (green) target group's ARN suffix, for alarms that must follow the active one. null for ROLLING."
  value       = try(aws_lb_target_group.green[0].arn_suffix, null)
}

output "deployment_strategy" {
  description = "ROLLING or BLUE_GREEN."
  value       = var.deployment_strategy
}
