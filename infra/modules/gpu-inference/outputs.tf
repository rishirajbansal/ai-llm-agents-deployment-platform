output "service_url" {
  description = "Base URL of vLLM behind the internal ALB (OpenAI API at <url>/v1)."
  value       = "http://${aws_lb.this.dns_name}"
}

output "alb_security_group_id" {
  description = "Security group of the internal ALB (add client egress rules to it)."
  value       = aws_security_group.alb.id
}

output "weights_bucket" {
  description = "S3 bucket holding the model weights."
  value       = local.bucket
}

output "weights_s3_uri" {
  description = "Upload the Hugging Face model folder here (scripts/upload_model_weights.sh)."
  value       = local.weights_uri
}

output "vllm_ecr_repository_url" {
  description = "Mirror vllm/vllm-openai here (make gpu-images)."
  value       = aws_ecr_repository.vllm.repository_url
}

output "weights_sync_ecr_repository_url" {
  description = "Push services/model-weights-sync here (make gpu-images)."
  value       = aws_ecr_repository.weights_sync.repository_url
}

output "cluster_name" {
  value = aws_ecs_cluster.this.name
}

output "service_name" {
  value = aws_ecs_service.this.name
}

output "autoscaling_group_name" {
  value = aws_autoscaling_group.this.name
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.this.name
}

output "served_model_name" {
  value = var.served_model_name
}

output "schedule" {
  description = "Working-hours window, or null when the schedule is off."
  value       = var.schedule_enabled ? "${join(",", var.schedule_days)} ${var.schedule_start}-${var.schedule_stop} ${var.schedule_timezone}" : null
}
