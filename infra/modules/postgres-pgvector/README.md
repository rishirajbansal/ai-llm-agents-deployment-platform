# postgres-pgvector

RDS PostgreSQL in private subnets. Used now by the LiteLLM gateway (virtual keys, teams, budgets, spend logs, in the
`litellm` database) and later by RAG (`CREATE EXTENSION vector;` in its own database, `services/ingestion`).

- Encrypted storage (gp3, autoscaling), `rds.force_ssl = 1`, slow-statement and connection logging to CloudWatch.
- Security group with ingress only from `allowed_security_groups`; no public access.
- Multi-AZ, deletion protection and final snapshot are inputs (on in prod, off in dev).
- IAM database authentication is enabled so apps can move to IAM tokens later.

**Why the password is passed in instead of `manage_master_user_password`:** RDS-managed secrets rotate every 7 days by
default. ECS injects secrets only when a task starts, so after a rotation new DB connections from running tasks
fail until they are restarted. The environment generates the password, stores it in Secrets Manager and passes it
here; rotate it deliberately with the runbook (`docs/runbooks/rotate-secrets.md`).

Key inputs: `name`, `vpc_id`, `subnet_ids`, `allowed_security_groups`, `database_name`, `password`, `instance_class`,
`multi_az`. Outputs: `address`, `port`, `database_name`, `username`, `security_group_id`.
