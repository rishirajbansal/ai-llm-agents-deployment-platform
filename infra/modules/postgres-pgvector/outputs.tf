output "address" {
  description = "Hostname of the instance (resolvable inside the VPC)."
  value       = aws_db_instance.this.address
}

output "port" {
  description = "Database port."
  value       = aws_db_instance.this.port
}

output "database_name" {
  description = "Initial database name."
  value       = aws_db_instance.this.db_name
}

output "username" {
  description = "Master username."
  value       = aws_db_instance.this.username
}

output "security_group_id" {
  description = "Security group of the database (add client egress rules to it)."
  value       = aws_security_group.this.id
}

output "instance_id" {
  description = "RDS instance identifier (for CloudWatch metrics and alarms)."
  value       = aws_db_instance.this.identifier
}

output "resource_id" {
  description = "DbiResourceId, used in rds-db:connect ARNs for IAM database authentication."
  value       = aws_db_instance.this.resource_id
}
