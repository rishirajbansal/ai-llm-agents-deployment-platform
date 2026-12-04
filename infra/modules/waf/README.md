# waf module

Regional web ACL for internal ALBs behind API Gateway: rate limit per client IP taken from X-Forwarded-For,
AWS Core rule set, Known bad inputs; logging to `aws-waf-logs-<name>` (KMS) with the Authorization header redacted.
