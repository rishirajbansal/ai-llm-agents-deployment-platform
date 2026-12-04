# ADR 0008: Cost engineering: per-request cost lines, a per-tenant dashboard, and a priced benchmark

- Status: Accepted
- Date: 2026-12-03

## Context
LiteLLM already stores spend per key and team in Postgres and enforces budgets, but that view has gaps: it only
counts model tokens (and only for models in its cost map, which has no Gemma 3 on Bedrock and nothing for our
vLLM route), it is not in CloudWatch next to the rest of the platform, and it can't answer "which model should
this traffic use at this volume". Since Phase 5 every call also pays the Bedrock guardrail twice, which LiteLLM
does not count at all.

## Decision
- **Prices live in `gateway/config.yaml` (`model_info`)** for every deployment: Bedrock list prices, and an
  internal chargeback rate for vLLM. LiteLLM spend, tenant budgets and the cost lines all use the same numbers;
  a test keeps them equal to `evals/benchmark/pricing.json`.
- **One `llm_cost` JSON line per call** from a LiteLLM callback (`gateway/cost_logger.py`): tenant (team id),
  key, alias and deployment actually used, tokens, model cost, guardrail text units and cost, latency, cache hit,
  errors. Sizes only, never prompt or answer text.
- **Metrics from logs, not code:** CloudWatch metric filters on those lines publish cost, tokens, requests, cache
  hits and errors per tenant, per model and in total; a CloudWatch dashboard charts them next to Logs Insights
  tables. Alarms warn when a tenant's day costs more than 1/30 of its monthly budget; LiteLLM still enforces.
- **Benchmark through the gateway** (`gateway/benchmark/run_benchmark.py`): the same 26 support questions (short,
  medium, long-context) on a small Bedrock model (Gemma 3 4B), a large one (Gemma 3 27B) and vLLM (Qwen3 8B on one
  L4), with fallbacks off, plus a concurrency sweep for throughput. `evals/benchmark/cost_model.py` prices it at
  10k, 100k and 1M requests a month: Bedrock linear in tokens, vLLM in whole GPUs sized for the peak hour within
  a p95 latency SLO, every option plus the guardrail.

## Consequences
- Cost per tenant and per model is visible within minutes, without a separate billing pipeline, and the numbers
  are traceable to a price list in the repo. They are estimates at list price, not the AWS bill: Cost Explorer
  remains the source of truth (discounts, free tiers, data transfer, logs).
- The guardrail is billed per 1,000 characters per check, not per token: for short calls on small models it can
  cost more than the model. That is now visible per request, and it is the main lever for cheap traffic (shorter
  checked text, fewer paid policies, or no guardrail on internal-only routes).
- vLLM only pays off when traffic keeps a GPU busy: one instance is a fixed floor for all active hours. The
  benchmark gives the break-even volume and the chargeback rate to set for the `private` route.
- Adding a model means adding its price to `model_info` (a test fails otherwise) and to `pricing.json`.
- Log volume grows by one line per call (~500 bytes): about $0.25 of CloudWatch ingestion per million calls.
