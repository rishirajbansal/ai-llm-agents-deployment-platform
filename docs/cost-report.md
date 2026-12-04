# Cost report

| | |
|---|---|
| **Purpose** | What the platform costs to run and per request, how that changes with volume and model, and how to lower it |
| **Audience** | Founders, budget owners, architects choosing between managed and self-hosted models |
| **Measured** | Benchmark `reports/benchmark-20261203-202153` (26 questions per model through the gateway, guardrail on), us-east-1 list prices of 2026-12-03 |
| **Reproduce** | `make cost-benchmark ENV=dev`, `make cost-model RESULTS=...`, `make cost-report DAYS=30` |
| **Decision record** | [ADR 0008: cost engineering](adr/0008-cost-engineering.md) |

> [!NOTE]
> **Summary.**
> - A request costs **$0.81 per 1,000** on Gemma 3 4B, and **99% of that is the Bedrock Guardrail**, not the
>   model: two checks per call at $0.0004 each, against $0.0000075 of tokens.
> - The large model (Gemma 3 27B) costs only **4% more** per request here, with the same measured quality, so
>   model size is not the cost lever for short requests. **Guardrail policy is.**
> - At these request sizes, **self-hosting on a GPU only pays off for data residency, not cost**: the GPU floor
>   (≈ $260/month on a working-hours schedule) buys about 35 million requests' worth of Gemma 3 4B tokens.
> - Running the dev platform costs **≈ $0.40/hour**; destroy it between sessions.

## 1. Unit economics

```mermaid
flowchart LR
    R["1 request"] --> M["Model tokens<br/>input × price_in + output × price_out"]
    R --> G["Guardrail<br/>2 checks × text units × $0.0004"]
    R --> P["Platform share<br/>fixed monthly cost ÷ requests"]
    M & G & P --> T["Cost per request"]
```

| Part | How it is priced | Gemma 3 4B, measured | Share |
|---|---|---|---|
| Model tokens | 84 input × $0.04/1M + 52 output × $0.08/1M | $0.0000075 | ~1% |
| Guardrail | 2 checks (prompt, answer) × 1 text unit (≤ 1,000 characters) × ($0.15 content + $0.15 topics + $0.10 PII per 1,000 units) | $0.0008 | ~99% |
| **Variable cost per request** | | **$0.000807** | |
| Platform share | ≈ $220/month shared platform ÷ monthly requests | $0.022 at 10k/month, $0.0002 at 1M/month | falls with volume |

Every gateway call writes these parts to one `llm_cost` log line (tenant, key, model, tokens, model cost, guardrail
cost, latency), so the same numbers appear per tenant on the cost dashboard.

## Benchmark results

Same 26 questions through the gateway, guardrail on, `max_tokens` 400.

| Option | Model | Tokens in / out (avg) | Variable cost per request | p50 / p95 latency | Quality (expected words found) |
|---|---|---|---|---|---|
| small | Gemma 3 4B | 84 / 52 | **$0.000807** | **0.88 s** / 1.94 s | 89% |
| large | Gemma 3 27B | 86 / 48 | $0.000838 | 1.23 s / 2.40 s | 88% |
| private | Qwen3 8B on vLLM | n/a | n/a | n/a | GPU tier was off during the run (HTTP 503) |

### Monthly cost by volume

Traffic in 250 active hours a month, peak hour 3 × average. The shared platform (≈ $220/month) comes on top of
every option.

| Requests / month | small: tokens | small: guardrail | **small: total** | **large: total** | Per 1,000 requests (small / large) |
|---|---|---|---|---|---|
| 10,000 | $0.08 | $8.00 | **$8.07** | **$8.38** | $0.81 / $0.84 |
| 100,000 | $0.75 | $80.00 | **$80.75** | **$83.82** | $0.81 / $0.84 |
| 1,000,000 | $7.50 | $800.00 | **$807.50** | **$838.22** | $0.81 / $0.84 |

```mermaid
xychart-beta
    title "Variable cost per month (USD), Gemma 3 4B"
    x-axis ["10k", "100k", "1M"]
    y-axis "USD" 0 --> 850
    bar [8.00, 80.00, 800.00]
    bar [0.08, 0.75, 7.50]
```
<sub>Upper bars: guardrail. Lower bars: model tokens.</sub>

## 2. Managed vs self-hosted: break-even

Self-hosting replaces only the **model token** cost. The guardrail runs on the `private` route too, and the
platform cost stays the same.

| | Bedrock Gemma 3 4B | vLLM Qwen3 8B on 1 × g6.xlarge |
|---|---|---|
| Cost shape | Linear: $7.50 per 1M requests (tokens) | Step function: whole GPU instances, ALB and endpoints always on |
| Floor | $0 | ≈ $200 instance (250 h) + ≈ $60 ALB and ECS endpoints = **≈ $260/month** |
| Break-even (tokens only) | | ≈ $260 ÷ $7.50 per 1M ≈ **35M requests/month** |
| At that volume | | ≈ 39 requests/s in working hours: beyond one L4 for an 8B model, so more GPUs and a higher floor |

**Conclusion:** for short requests on small models, Bedrock is cheaper at every realistic volume. Choose
self-hosting for **data residency, latency control or a fine-tuned model**, and size it with
`make cost-benchmark` once the GPU tier is on (`make gpu-on`): the report then adds measured throughput, the GPU
count per volume and the chargeback rate for the `private` alias.

> [!TIP]
> The break-even moves sharply with request size. Long prompts (RAG context, agents with tool results) raise the
> token cost per request by 10-100×, and the guardrail is priced per 1,000 *characters*, so re-run the benchmark
> with your real prompts before deciding.

## 3. Fixed cost of the platform

Approximate us-east-1 on-demand rates; check the current price list for your region.

| Component | dev (running) | prod (always on) |
|---|---|---|
| VPC interface endpoints (10-13 × AZs × $0.01/h) | ≈ $0.20/h (2 AZs) | ≈ $0.33/h (3 AZs) |
| Internal ALBs (API, gateway, agent) | ≈ $0.07/h + LCUs | same |
| Fargate tasks (API, gateway, agent) | ≈ $0.10/h (1 each) | ≈ $0.30/h (2 each, 1 vCPU / 2 GB) |
| RDS Postgres | db.t4g.micro ≈ $0.016/h | db.t4g.medium Multi-AZ ≈ $0.13/h |
| ElastiCache Redis | 1 × cache.t4g.micro ≈ $0.016/h | 2 × cache.t4g.small ≈ $0.064/h |
| WAF, KMS, GuardDuty, CloudTrail, dashboards, alarms | ≈ $25-35/month | ≈ $40-60/month |
| X-Ray traces | $5 per million traces | same (sample at high volume) |
| **Total** | **≈ $0.40/h (≈ $300/month if left on)** | **≈ $700-900/month before traffic** |

<details markdown="1">
<summary><b>Per-phase detail (dev)</b></summary>

| Phase | Item | Approx. |
|---|---|---|
| 1-2 | 7 interface endpoints × 2 AZs | $0.14/h |
| 1-2 | API and gateway ALBs | $0.045/h + LCUs |
| 1-2 | API task (0.5 vCPU, 1 GB), gateway task (1 vCPU, 2 GB) | $0.075/h |
| 2 | RDS db.t4g.micro + 20 GB gp3; Redis cache.t4g.micro | $0.032/h + $2.30/month |
| 2 | Secrets (master key, DB password, Redis token, 1 per tenant key) | $0.40/month each |
| 3 | g6.xlarge (1 × L4) on schedule (weekdays 08:45-20:00 ≈ 250 h) | ≈ $200/month vs ≈ $590 always on; Spot cuts 60-70% |
| 3 | vLLM ALB + `ecs`, `ecs-agent`, `ecs-telemetry` endpoints | ≈ $0.08/h always on |
| 3 | ECR (vLLM image ~11 GB) + S3 weights (~16 GB) | ≈ $1.50/month |
| 4 | Agent task (ARM64, 0.5 vCPU, 1 GB) + ALB | ≈ $0.045/h |
| 4 | `lambda` + `bedrock-agentcore.gateway` endpoints | $0.04/h |
| 4 | AgentCore Runtime | $0 idle; ≈ $0.0007 per 10 s turn |
| 4 | Lambdas, DynamoDB on-demand, S3, Titan embeddings ($0.02/1M tokens) | cents at test volumes |
| 5 | WAF (ACL + 3 rules), KMS key, GuardDuty, CloudTrail, API Gateway, Cognito | ≈ $15-25/month at test volumes |
| 6 | Cost dashboard, 24 metric filters, tenant alarms, `llm_cost` log ingestion | ≈ $8/month |
| 7 | `xray` endpoint ($0.02/h), ops dashboard + 18 alarms, X-Ray traces | ≈ $20/month + $5 per million traces |
| 7 | One eval run (52 turns) / one `load` profile (~5,000 calls) | ≈ $0.30 / ≈ $4 |

</details>

### Model prices used

From `gateway/config.yaml` (`model_info`), kept equal to `evals/benchmark/pricing.json` by a test.

| Alias | Model | Input / output per 1M tokens |
|---|---|---|
| `fast` | Gemma 3 4B | $0.04 / $0.08 |
| `smart` | Gemma 3 12B | $0.09 / $0.29 |
| `smart-fallback` | Gemma 3 27B | $0.23 / $0.38 |
| `agent`, `fast-fallback` | Nova 2 Lite (us. inference profile) | $0.33 / $2.75 |
| `private` | Qwen3 8B on vLLM | chargeback $0.20 / $0.80 (set from the benchmark) |
| Guardrail | content filters + denied topics + sensitive information | $0.15 + $0.15 + $0.10 per 1,000 text units, per check |

## 4. Cost levers

Ordered by impact for this platform's traffic.

| Lever | Effect | Trade-off | Where |
|---|---|---|---|
| **Guardrail policy per route** | Up to −99% per request: e.g. content filters only for low-risk internal tenants ($0.15 instead of $0.40 per 1,000 units), or input-only checks | Less protection on that route; decide per tenant with security | `infra/modules/guardrail`, `gateway/config.yaml` |
| **Response cache** (opt-in, per tenant) | A hit skips the model *and* the guardrail | Only for repeated exact questions; stale answers until TTL | `{"cache": {"use-cache": true}}` |
| **Route by task** | `fast` for classification/extraction, `smart` only where needed | Quality per task must be checked with evals | Aliases in `gateway/config.yaml` |
| **Cap output** | `MAX_TOKENS_LIMIT`, per-alias `max_tokens` | Truncated long answers | API settings, gateway config |
| **Budgets and limits** | Hard monthly budget and rpm/tpm per tenant and key | Tenants hit 429 when they exceed | `gateway/tenants/tenants.yaml` |
| **Destroy / schedule dev** | ≈ $300/month saved when off; GPU only in working hours | Redeploy time (~40 min) | `make destroy`, GPU schedule |
| **Batch inference** | ≈ −50% on tokens for offline jobs | Hours of latency; tokens are ~1% of cost here | Bedrock batch jobs |
| **Spot GPUs** | −60-70% on the GPU tier | Interruptions | `gpu.use_spot` |
| **Trace sampling** | X-Ray cost ÷ 10 at high volume | Fewer traces to debug with | `OTEL_TRACES_SAMPLER` |

## 5. Monitoring cost

| Tool | Shows | Command |
|---|---|---|
| Cost dashboard | Requests, tokens, model + guardrail cost per tenant and model, cache hits, errors | `make cost-dashboard ENV=<env>` |
| Cost report | Same, as a table for a period | `make cost-report ENV=<env> DAYS=30` |
| Tenant alarms | Daily cost per tenant above its budget share | SNS / console |
| Runbook | What to do when cost jumps | [cost-spike](runbooks/cost-spike.md) |

```text
filter event = "llm_cost"
| stats count(*) as requests, sum(total_cost_usd) as usd, 1000 * avg(total_cost_usd) as usd_per_1k
  by tenant, model_group
```

## 6. Method and limits

- **Measured:** tokens, guardrail text units, latency and charge per request, from the gateway's own cost lines
  during the benchmark. **Estimated:** fixed costs (list prices × hours) and the vLLM floor.
- The benchmark uses short support-style questions; RAG and agent turns are longer (2-4 model calls per turn,
  more context). Re-run with your traffic before deciding on models or hosting.
- Quality in the benchmark is a sanity check (expected words found), not the eval suite; use [evals](evals.md)
  for quality decisions.
- Prices change; `evals/benchmark/pricing.json` records the date they were taken.
