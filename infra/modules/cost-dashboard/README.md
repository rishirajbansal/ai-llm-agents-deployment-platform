# cost-dashboard module

Per-tenant LLM cost dashboard from the gateway's `llm_cost` log lines (`gateway/cost_logger.py`).

- **Metric filters** on the gateway log group publish, in namespace `LLMPlatform/Cost` (configurable):
  `Requests`, `CostUSD` (model + guardrail), `ModelCostUSD`, `GuardrailCostUSD`, `PromptTokens`,
  `CompletionTokens`, `CacheHits`, `Errors`, each three ways: by `Tenant`, by `Model` (gateway alias) and as a total.
  24 filters on one log group (the limit is 100).
- **Dashboard**: hourly cost and requests per tenant, cost per model, tokens per tenant, model vs guardrail cost
  for the time range, and Logs Insights tables (cost by tenant; by tenant + model + deployment actually used;
  top keys; latency p50/p95 and errors per model).
- **Alarms** (optional): `tenant_monthly_budgets_usd = { acme = 50 }` alarms when a tenant's day costs more than
  1/30 of its monthly budget, to `alarm_topic_arn` if set. Enforcement stays with LiteLLM budgets.

Metrics only exist after the first `llm_cost` line arrives, and filters do not backfill older logs.
Cost is what the gateway computes (list prices from `model_info`, guardrail per text unit), not the AWS bill:
compare with Cost Explorer for the billed amount.

```hcl
module "cost_dashboard" {
  source         = "../../modules/cost-dashboard"
  name           = "llm-cost-dev"
  log_group_name = module.gateway.log_group_name
}
```
