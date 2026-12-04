# redis

ElastiCache (Redis OSS or Valkey) replication group in private subnets, for the LiteLLM gateway's response cache
and its shared rate-limit, spend and budget counters.

- TLS in transit (`transit_encryption_enabled`) + AUTH token, encryption at rest (customer-managed key with
  `kms_key_arn`).
- Security group with ingress only from the security groups you pass in `allowed_security_groups`.
- `num_cache_clusters >= 2` turns on automatic failover and Multi-AZ (prod).
- Slow log to CloudWatch.
- `engine = "valkey"` is a drop-in, cheaper option on ElastiCache; no client changes.

Data here is rebuildable: cached responses expire, counters are flushed to Postgres every `proxy_batch_write_at`
seconds, so snapshots are off by default.

Key inputs: `name`, `vpc_id`, `subnet_ids`, `allowed_security_groups`, `auth_token`, `node_type`,
`num_cache_clusters`. Outputs: `primary_endpoint_address`, `port`, `security_group_id`.
