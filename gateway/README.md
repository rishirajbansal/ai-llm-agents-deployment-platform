# gateway: LiteLLM on ECS Fargate

One OpenAI-compatible endpoint in front of Amazon Bedrock. Callers ask for an **alias**, not a model ID:

| Alias | Model (Bedrock inference profile) | Fallback | Use for |
|---|---|---|---|
| `fast` | Claude Haiku 5.5 `us.anthropic.claude-haiku-5-5` | Claude Haiku 4.5 | classification, extraction, routing, short answers |
| `smart` | Claude Sonnet 5.5 `us.anthropic.claude-sonnet-5-5` | Claude Sonnet 5 | reasoning, long answers, agents, code |
| `private` | Qwen3 8B on vLLM, self-hosted (`infra/modules/gpu-inference`) | `fast` (when the GPU tier is off) | data stays on our GPU instances; fixed hourly cost |

Change the model behind an alias in `config.yaml`, rebuild, deploy: no caller changes.

```
Tenant app ──► Internal ALB ──► ECS Fargate: LiteLLM :4000 ─────────────► bedrock-runtime VPC endpoint ──► Bedrock
(virtual key)   llm-gw-<env>      │  1. key → team (tenant): budget, rpm/tpm, allowed aliases
                                  │  2. cache lookup (opt-in, namespaced per tenant)
                                  │  3. route alias → model, retries, fallback
                                  ├──► RDS Postgres (TLS)        keys, teams, budgets, spend logs
                                  └──► ElastiCache Redis (TLS)   response cache, shared rpm/tpm/spend counters
```

## Files

| File | Purpose |
|---|---|
| `config.yaml` | Aliases, fallbacks, retries, timeouts, master key from env. **Single source of truth**: Terraform reads it to build the IAM policy |
| `Dockerfile` | LiteLLM image + baked-in config (tasks can't pull from ghcr.io, so the image lives in ECR) |
| `smoke_test.py` | Stdlib-only check of health, `/v1/models`, `fast`, `smart` and streaming; runs inside a task |
| `tenant_cache.py` | Pre-call hook: namespaces every cache key by the caller's team, ignores client-chosen namespaces |
| `tenants/tenants.yaml` | Tenants (teams) and their virtual keys with budgets, rate limits and allowed aliases |
| `tenants/provision_tenants.py` | Idempotent sync of `tenants.yaml` to LiteLLM; stores new keys in Secrets Manager; spend report |
| `tests/` | Config checks, tenant sync against a fake LiteLLM API, cache hook (30 tests, no AWS) |

Terraform in `infra/envs/<env>/main.tf`: `module "gateway"` (`infra/modules/ecs-service`), `module "gateway_db"`
(`infra/modules/postgres-pgvector`, database `litellm`), `module "gateway_redis"` (`infra/modules/redis`) and three
Secrets Manager secrets (master key, DB password, Redis AUTH token).

## Deploy (dev)

```bash
make init ENV=dev
make deploy-phase-2 ENV=dev       # gateway image, LiteLLM + RDS + Redis, tenant keys (after deploy-phase-1)
make gateway-smoke ENV=dev        # smoke_test.py in a one-off gateway task, against the gateway ALB
make gateway-tenants-plan ENV=dev # dry run of tenants.yaml
make gateway-tenants ENV=dev      # create teams + virtual keys; keys stored in Secrets Manager
make gateway-spend ENV=dev        # spend vs budget per tenant and key
```

The first start after adding Postgres takes longer: LiteLLM runs its Prisma migrations against the empty database.

Before the first deploy, enable model access for all four models in the Bedrock console of your region.

## Call it (from inside the VPC)

Apps use **their tenant's virtual key**, never the master key:

```bash
KEY=$(make -s gateway-tenant-key ENV=dev TENANT=acme ALIAS=acme-prod | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')
URL=$(make -s gateway-url ENV=dev)

curl -s $URL/v1/chat/completions -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d '{"model": "fast", "messages": [{"role": "user", "content": "Classify: refund request or bug report?"}]}'
```

```python
from openai import OpenAI   # any OpenAI SDK works

client = OpenAI(base_url=f"{URL}/v1", api_key=KEY)
answer = client.chat.completions.create(model="smart", messages=[{"role": "user", "content": "Plan a VPC for an LLM app"}])
```

The response header `x-litellm-model-id` shows which deployment served the call (`*-fallback-*` = fallback used).

## Tenants, virtual keys and spend limits

A **tenant** is a LiteLLM **team** (`team_id` = tenant id). Each tenant has one or more **virtual keys** (one per app
or environment). Limits apply at both levels; a request must pass both:

| Limit | Team (tenant) | Key | When exceeded |
|---|---|---|---|
| `max_budget` + `budget_duration` | all keys together, e.g. $50 / 30d | one key, e.g. $5 / 30d for staging | `400 Budget has been exceeded` until the window resets |
| `rpm_limit` / `tpm_limit` | requests / tokens per minute | same, per key | `429` |
| `models` | aliases the tenant may use | subset per key (staging: `fast` only) | `401` / `403` "key not allowed to access model" |

Spend is computed from token usage x the model prices in LiteLLM's bundled cost map, per request, and written to
Postgres in batches (`proxy_batch_write_at: 10`). Live counters are in Redis (`coordination_redis`), so all tasks
enforce the same limits; without it, 3 tasks would allow 3 x the rpm.

Change limits in `tenants/tenants.yaml`, rebuild the image (the file ships in it), deploy, then `make gateway-tenants`.
The sync is idempotent: existing keys are updated in place (same secret value), new keys are created and stored
once in Secrets Manager under `llm-<env>/tenants/<tenant>/<alias>` (LiteLLM keeps only a hash). Nothing is deleted;
keys not in the file are reported as unmanaged.

Try the limits on dev:

```bash
# staging key may not use smart
curl -s $URL/v1/chat/completions -H "Authorization: Bearer $STAGING_KEY" -H "Content-Type: application/json" \
  -d '{"model": "smart", "messages": [{"role": "user", "content": "hi"}]}'        # -> error, model not allowed

# key info: spend, budget, reset time
curl -s "$URL/key/info" -H "Authorization: Bearer $STAGING_KEY"
```

## Caching

Exact-match response cache in ElastiCache, **opt-in per request**:

```json
{"model": "fast", "messages": [...], "cache": {"use-cache": true}}
```

The response header `x-litellm-cache-key` shows the key, prefixed `tenant:<team_id>:`. `tenant_cache.py` sets that
prefix from the caller's key and drops any `namespace` the client sends, so one tenant can never read another
tenant's cached answers (tested locally on LiteLLM 1.111). Cached responses cost nothing and don't count toward the
budget. Use it for repeated, deterministic calls (classification, FAQ-style prompts), not for conversations.

If Redis is unreachable, LiteLLM keeps serving: caching stops and rate-limit counters become per task (logged as
`Error connecting to ... Redis`). Alarm on that log line. If Postgres is unreachable, requests are rejected
(`allow_requests_on_db_unavailable: false`): keys can't be checked, so fail closed.

## Design decisions

- **Aliases, not model IDs, in callers.** Upgrading Haiku 5.5 to its successor is one line in `config.yaml`.
- **Fallback to a different model version**, after 2 retries with backoff. Throttling on one model rarely hits the other.
  For an outage on a whole tier, add `fast` at the end of the `smart` list to degrade instead of failing.
- **No `model_group_alias` (e.g. `gpt-4o-mini: fast`).** Booting LiteLLM 1.111 showed that requests to such names skip
  the fallbacks; a test now blocks them.
- **`private` has an internal price** (`input_cost_per_token` / `output_cost_per_token` in `config.yaml`): vLLM models
  aren't in LiteLLM's cost map, and without a price tenant budgets would never count them.
- **IAM derived from the config.** `yamldecode(file("gateway/config.yaml"))` lists the models; the task role can invoke
  exactly those inference profiles and their underlying models, nothing else.
- **No internet route.** Image in ECR, bundled model cost map (`LITELLM_LOCAL_MODEL_COST_MAP=True`), Bedrock through the
  VPC endpoint. Same network rules as `services/api` (ADR 0001).
- **Health checks on `/health/liveliness`** (no key). `/health` calls every model and costs tokens on every probe.
- **Timeouts below the ALB idle timeout** (240 s < 300 s), `stream_timeout` caps the wait for the first token.
- **Master key in Secrets Manager**, injected by ECS. It is an admin key: give apps virtual keys (next step).

## Next steps

1. Point `services/api` and `services/agent` at the gateway instead of calling Bedrock directly.
3. Prometheus/OTel callbacks → `infra/modules/observability`; alarms on 5xx, fallback rate, budget > 80%,
   Redis connection errors.
4. Soft budgets (`soft_budget`) with alert webhooks before tenants hit the hard limit.
5. Pin `LITELLM_IMAGE` in the Dockerfile to a release tag or digest, and build ARM64 for Graviton.
