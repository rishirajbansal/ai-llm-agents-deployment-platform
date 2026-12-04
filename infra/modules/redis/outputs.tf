output "primary_endpoint_address" {
  description = "Primary endpoint (writes and reads). Follows the primary on failover."
  value       = aws_elasticache_replication_group.this.primary_endpoint_address
}

output "reader_endpoint_address" {
  description = "Reader endpoint (replicas)."
  value       = aws_elasticache_replication_group.this.reader_endpoint_address
}

output "port" {
  description = "Port."
  value       = local.port
}

output "security_group_id" {
  description = "Security group of the cache (add client egress rules to it)."
  value       = aws_security_group.this.id
}

output "replication_group_id" {
  description = "Replication group ID (for CloudWatch metrics and alarms)."
  value       = aws_elasticache_replication_group.this.id
}
