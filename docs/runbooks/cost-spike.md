# Runbook: cost spike

**Alarms:** `llm-cost-<env>-<tenant>-daily-cost` (tenant's cost today above its monthly budget ÷ 30)
**Signals:** the cost dashboard jumps; a tenant starts receiving "Budget has been exceeded" (HTTP 429); AWS Budgets
or Cost Anomaly Detection e-mail; a larger bill than the [cost report](../cost-report.md) predicts.
**Severity:** SEV3; SEV2 if it looks like abuse (unknown key, traffic from an unexpected source) or a runaway loop.

Two different things can spike:

| | Variable (per request) | Fixed (per hour) |
|---|---|---|
| What | Model tokens, guardrail checks, X-Ray traces, log ingestion | Endpoints, ALBs, tasks, RDS, Redis, GPU instances |
| Seen on | Cost dashboard, `llm_cost` lines | AWS Cost Explorer by service / tag `Environment` |
| Typical cause | Traffic, longer prompts, a loop, a pricier model | An environment or GPU tier left on, scale-out that didn't scale in |

## 1. Who and what? (5 minutes)

Cost dashboard (`make cost-dashboard ENV=<env>`) or Logs Insights on the gateway log group:

```text
filter event = "llm_cost"
| stats count(*) as requests, sum(total_cost_usd) as usd, sum(guardrail_cost_usd) as guardrail_usd,
        avg(prompt_tokens) as in_tokens, avg(completion_tokens) as out_tokens
  by tenant, key_alias, model_group, deployment, bin(1h)
| sort usd desc
```

## 2. Why?

| Pattern in the numbers | Likely cause | Action |
|---|---|---|
| `requests` up, tokens per request flat | More traffic (legitimate or not) | Legitimate: raise the budget deliberately. Unknown source: go to 3 |
| `in_tokens` per request up | Longer prompts: more RAG context, conversation history not trimmed | Cap context / history in the caller; check `search_docs` passage count |
| `out_tokens` up | Verbose answers, `max_tokens` raised | Lower `max_tokens` per alias, `MAX_TOKENS_LIMIT` in the API |
| `deployment` = a fallback (e.g. Nova 2 Lite for `fast`) | Primary throttled, traffic on a pricier model ($2.75 vs $0.08 per 1M output tokens) | [Model calls failing](llm-errors.md): fix the quota |
| Many calls per agent turn for one thread | Agent loop (tool keeps failing, model retries) | Check `max_steps`; [agent and tools](agent-tools.md) |
| `guardrail_usd` up with flat tokens | Longer texts (billed per 1,000 characters per check) | Expected with long inputs; review guardrail policy per route ([cost levers](../cost-report.md#4-cost-levers)) |
| Cache hits dropped | Cache disabled or keys changed | Callers send `{"cache": {"use-cache": true}}` |
| Fixed cost up, traffic flat | dev left running, GPU outside schedule, tasks not scaling in | `make gpu-status`, scaling activity; `make destroy ENV=dev` when idle |

## 3. Contain

From least to most disruptive. Gateway admin calls use the master key from inside the VPC (one-off task) or a
tenant change in `gateway/tenants/tenants.yaml` + `make gateway-tenants ENV=<env>`.

1. **Lower the tenant's limits** in `tenants.yaml` (`max_budget`, `rpm_limit`, `tpm_limit`), then
   `make gateway-tenants ENV=<env>`. Callers above the limit get HTTP 429, nothing else breaks.
2. **Restrict the models** the tenant or key may call (e.g. `models: [fast]`).
3. **Block one key** (suspected leak or abuse): LiteLLM `POST /key/block` with the key, through a one-off gateway
   task; rotate it afterwards and hand the tenant a new key.
4. **GPU or idle environment:** `make gpu-off ENV=<env>`; `make destroy ENV=dev`.

## 4. Verify
- The tenant's hourly cost is back on its trend in the cost dashboard; the daily-cost alarm returns to OK the next
  day.
- `make cost-report ENV=<env> DAYS=7` matches what the tenant expects to pay.

## 5. Afterwards
- Agree the new budget with the tenant if the growth is legitimate.
- If a loop or a prompt change caused it: add a test or an eval case, and a guard in code (`max_steps`, context cap).
- Consider AWS Cost Anomaly Detection on the account for spend outside the gateway.
