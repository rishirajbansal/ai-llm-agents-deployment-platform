# Runbook: rotate gateway secrets

ECS reads secrets when a task starts, so every rotation is: change the secret, change the backend, restart tasks.

## Postgres password (dev or prod)

```bash
cd infra/envs/<env>
terraform apply -replace=random_password.gateway_db
```

Terraform updates the secret and the RDS master password in one apply. Then restart the gateway so new tasks read it:

```bash
aws ecs update-service --cluster $(terraform output -raw gateway_cluster_name) \
  --service $(terraform output -raw gateway_service_name) --force-new-deployment
```

Running tasks keep their open connections; new connections fail until the restart completes, so do it right after
the apply, or in a quiet period.

## Redis AUTH token

`terraform apply -replace=random_password.gateway_redis_auth`, then force a new deployment as above. ElastiCache
applies a new token immediately with the default `SET` strategy, so expect a short burst of Redis errors (requests
keep working; caching and shared counters pause). For zero downtime, use `auth_token_update_strategy = "ROTATE"`
first (old and new tokens both valid), deploy, then `SET`.

## Master key

`terraform apply -replace=random_password.litellm_master_key`, then force a new deployment. Tenant virtual keys are
not affected.

## A tenant's virtual key

Inside a gateway task: `POST /key/regenerate` with the key's token (old key stops working), store the new value in
`llm-<env>/tenants/<tenant>/<alias>`, and hand it to the tenant. For a leaked key, first `POST /key/block`.
