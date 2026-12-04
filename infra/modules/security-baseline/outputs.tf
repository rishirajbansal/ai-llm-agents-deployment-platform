output "kms_key_arn" {
  description = "Customer-managed key for secrets, logs, audit bucket and tool data."
  value       = aws_kms_key.this.arn
}

output "kms_key_alias" {
  description = "Alias of the key."
  value       = aws_kms_alias.this.name
}

output "audit_bucket_name" {
  description = "Bucket with CloudTrail (cloudtrail/) and Bedrock invocation logs (bedrock/)."
  value       = aws_s3_bucket.audit.bucket
}

output "trail_name" {
  description = "CloudTrail trail name."
  value       = aws_cloudtrail.this.name
}

output "guardduty_detector_id" {
  description = "GuardDuty detector ID (null when an existing detector is used)."
  value       = try(aws_guardduty_detector.this[0].id, null)
}
