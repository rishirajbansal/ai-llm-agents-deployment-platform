# Runbook: model calls failing (throttling, provider errors, budgets)

**Alarms:** `llm-ops-<env>-llm-errors`, `llm-ops-<env>-gateway-5xx`, `llm-ops-<env>-api-5xx`
**Symptoms:** callers get HTTP 429 / 500 / 503 from the gateway or the agent answers "agent not ready" / errors;
the cost dashboard shows `Errors` rising; agent turns fail.

## 1. Find out which kind of error (2 minutes)
Logs Insights on the gateway log group (`make gateway-logs` tails it):
```
filter event = "llm_cost" and status = "failure"
| stats count(*) as errors by error_type, model_group, deployment, tenant
| sort errors desc
```
| `error_type` | Meaning | Go to |
|---|---|---|
| `RateLimitError` / HTTP 429 from Bedrock | Bedrock throttling (on-demand quota) | 2 |
| `ServiceUnavailableError`, `InternalServerError`, `APIConnectionError` | provider outage, vLLM down, endpoint unreachable | 3 |
| `BadRequestError` with "Violated guardrail policy" | guardrail block (not an outage) | [guardrail-blocks](guardrail-blocks.md) |
| "Budget has been exceeded" / tenant 429 | LiteLLM budget or rpm/tpm limit of a key or team | 4 |
| `AuthenticationError` | wrong/expired virtual key, master key rotated | 5 |

Open one failing request's trace: the agent and API log lines carry `trace_id`; paste it in X-Ray
(`terraform output -raw xray_traces_url`). The `litellm_request` span shows the model, deployment and error.

## 2. Bedrock throttling
- Fallbacks should hide short bursts: `fast -> fast-fallback`, `smart -> smart-fallback`, `agent -> smart`
  (`gateway/config.yaml`). Check `deployment` in `llm_cost` lines: fallbacks serving traffic = primary throttled.
- Service Quotas -> Amazon Bedrock -> "On-demand model inference requests/tokens per minute for <model>":
  compare with the `Requests` and `PromptTokens` metrics of the cost dashboard. Request an increase, or move
  load to a cross-region inference profile (`us.` model IDs) which pools capacity.
- Short term: lower the noisy tenant's `rpm_limit` / `tpm_limit` in `gateway/tenants/tenants.yaml`, then
  `make gateway-tenants`.

## 3. Provider or route down
- Bedrock: AWS Health Dashboard for `bedrock` in the region; the fallback alias keeps serving if it is another model.
- `private` (vLLM): `make gpu-status`. Outside working hours the GPU tier is scaled to zero by design and
  `private` falls back to `fast`. Inside working hours: `make gpu-logs` (model load, OOM, weights sync).
- `APIConnectionError` to Bedrock from every deployment: the `bedrock-runtime` VPC endpoint is missing or its
  security group changed: `aws ec2 describe-vpc-endpoints --query 'VpcEndpoints[].[ServiceName,State]'`
  (re-create with `make deploy-phase-2`, which applies `module.network`).

## 4. Budgets and rate limits
- `make gateway-spend` shows spend vs budget per tenant and key. Raise the budget in `tenants.yaml` (and
  `make gateway-tenants`) only with the tenant owner's agreement: budgets exist to stop runaway costs.
- A daily cost alarm (`llm-cost-<env>-<tenant>-daily-cost`) usually fired before the budget ran out.

## 5. Keys
- Agent: its key is read from Secrets Manager (`llm-<env>/tenants/support/support-agent`); after re-provisioning,
  restart the agent (`aws ecs update-service --cluster agent-<env> --service agent-<env> --force-new-deployment`).

## Close
Errors back under the threshold for 5 minutes resolves the alarm (OK notification). Note the cause and the
time window; if a quota was the cause, add the new limit to `docs/cost-report.md`.
