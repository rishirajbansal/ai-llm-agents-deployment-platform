# Runbook: a service is down or unhealthy (API, gateway, agent; Postgres, Redis, front door)

**Alarms:** `llm-ops-<env>-<api|gateway|agent>-unhealthy`, `llm-ops-<env>-edge-5xx` (API Gateway), `llm-ops-<env>-rds-cpu`,
`llm-ops-<env>-rds-free-storage`
**Symptoms:** ALB answers 502/503, tasks restart in a loop, "unable to place a task", health checks fail.

## 1. What is ECS saying? (1 minute)
```bash
aws ecs describe-services --cluster <name> --services <name> \
  --query 'services[0].[desiredCount,runningCount,events[0:5].message]'
aws ecs list-tasks --cluster <name> --desired-status STOPPED --query 'taskArns[0:3]'
aws ecs describe-tasks --cluster <name> --tasks <arn> --query 'tasks[0].[stoppedReason,containers[].reason]'
```
Cluster/service names: `llm-api-<env>`, `llm-gw-<env>`, `agent-<env>` (same name for both).

## 2. Match the message
| Message | Cause | Fix |
|---|---|---|
| `ResourceInitializationError: unable to pull secrets or registry auth ... context deadline exceeded` | a VPC endpoint (secretsmanager, ecr.api, ecr.dkr, logs) is missing: no NAT, so nothing else reaches AWS APIs | `aws ec2 describe-vpc-endpoints --query 'VpcEndpoints[].[ServiceName,State]'`; re-create with `make deploy-phase-2` (applies `module.network`) |
| `... secret ... AWSCURRENT` not found | a secret was created without a value | `terraform apply` on the `aws_secretsmanager_secret_version` (the deploy targets reference versions) |
| `CannotPullContainerError ... not found` | image tag in `images.auto.tfvars` was never pushed | `make <api|gateway|agent>-image`, then the phase's deploy |
| Gateway exits at start: `db_auth: the database refused both the IAM token and the password` | the token is refused (task role lacks `rds-db:connect` for `dbuser:<resource id>/litellm`, or IAM auth is off on the instance) and the master user is already in `rds_iam` | check the `GatewayDbIamLogin` statement of the task role and `iam_database_authentication_enabled` on RDS; the `db_auth` log line has both errors |
| Gateway exits at start: `db_auth: database not reachable after 180 s` | RDS stopped/starting, or the RDS security group lacks the gateway | `aws rds describe-db-instances`; the `gateway_to_db` egress rule and the DB's ingress for the gateway SG |
| `{"event": "db_auth", "mode": "password"}` in the gateway log | the password worked but `rds_iam` couldn't be granted or the token was refused afterwards | works, but read the `reason`; fix the grant/IAM permission so the next start moves to tokens |
| Agent `/invocations` 503 "agent not ready" | gateway key secret, checkpoint DB or tool backend failed at start | `make agent-logs`; in-task check: `make agent-live-test` (dependency section) |
| Health check failing, app logs fine | container too slow to start, or the port/path changed | `health_check_start_period` / `health_check_grace_period` in the service's Terraform |
| `essential container exited` with OOM (exit 137) | task memory too small | raise `task_memory`, redeploy |

The circuit breaker rolls back a failed deployment by itself; a crash loop on the *current* version is a
dependency problem (rows above), not the deploy.

## 3. Data stores
- Postgres (`llm-gw-<env>`): CPU alarm -> RDS Performance Insights / `pg_stat_activity` from a task (ECS Exec);
  long agent checkpoint queries or ingestion bursts are the usual load. Storage alarm -> autoscaling storage is
  capped by `max_allocated_storage`; raise it or prune old checkpoints and spend logs.
- Redis: the gateway keeps answering without cache, but shared rate limits are lost; check
  `aws elasticache describe-replication-groups` status and the gateway log for Redis errors.

## 4. Front door
- `edge-5xx` (API Gateway 5xx) with healthy services behind: API Gateway integration timeout (30 s) on long agent turns
  ([latency-and-capacity](latency-and-capacity.md)), or the VPC link is down: `aws apigatewayv2 get-vpc-links`.
- 403 HTML pages: WAF rate limit (300 requests / 5 min per client IP) or a managed rule;
  `aws logs tail aws-waf-logs-llm-<env>` shows the terminating rule.

## Close
Service steady (`aws ecs wait services-stable ...`), targets healthy, alarm back to OK. If the cause was a missing
resource (endpoint, secret), find what removed it (CloudTrail: `DeleteVpcEndpoints`, `DeleteSecret`).
