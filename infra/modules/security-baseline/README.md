# security-baseline module

One customer-managed KMS key (rotation on; usable only through Secrets Manager, DynamoDB, S3, Lambda, RDS, SQS,
CloudWatch Logs, CloudTrail, Bedrock and AgentCore), an audit bucket (SSE-KMS, TLS only, versioned, expiring),
a multi-region CloudTrail trail with log file validation (+ write data events on chosen buckets), Bedrock model
invocation logging (text) to `s3://<audit>/bedrock/`, and a GuardDuty detector (`create_guardduty_detector`).
