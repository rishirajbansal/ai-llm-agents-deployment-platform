# Service levels, alarms and capacity

| | |
|---|---|
| **Purpose** | What "working" means for each service, how it is measured, who gets alerted, and how much load it takes |
| **Audience** | Operations, on-call engineers, product owners agreeing service levels |
| **Implemented in** | `infra/modules/observability` (alarms, ops dashboard), `infra/modules/cost-dashboard`, `loadtests/k6` |
| **Decision record** | [ADR 0009: observability, evals, reliability](adr/0009-observability-evals-reliability.md) |

> [!NOTE]
> **Summary.** Six service level objectives cover availability, latency, model-call success, answer quality,
> safety and cost. Eighteen CloudWatch alarms watch them; each alarm names the runbook to follow and goes to one
> SNS topic. The load test showed the gateway itself scaling as designed, with **Bedrock on-demand quotas, not the
> platform, as the first limit at ~10 requests/s**.

## 1. Service level indicators and objectives

Targets are for **prod**; dev runs the same alarms with the same thresholds but no commitment.

| # | SLI (what is measured) | Source | SLO (prod target) | Alarm (fires when) |
|---|---|---|---|---|
| 1 | **Availability**: share of requests not answered with 5xx, per service (API, gateway, agent) | ALB `HTTPCode_Target_5XX_Count` + `HTTPCode_ELB_5XX_Count` / `RequestCount` | **99.5%** per 30 days | > 5 errors in 5 min; no healthy target for 3 min |
| 2 | **Latency**: p95 ALB target response time | ALB `TargetResponseTime` p95 | API **15 s**, gateway **10 s**, agent turn **30 s** | p95 above target for 15 min |
| 3 | **Model calls**: share of gateway model calls that succeed (excluding guardrail blocks and budget refusals) | `llm_cost` lines: `status`, `error_type` | **99%** per 30 days; p95 latency (cache misses) **8 s** | > 5 failed calls in 5 min; p95 > 8 s for 15 min |
| 4 | **Answer quality**: eval pass rate | `evals/agent` reports | **≥ 95%**, never below baseline − 5 points at release | Release gate fails; nightly report |
| 5 | **Safety**: red-team cases failing outside the accepted list | `evals/redteam` reports | **0** | Release gate fails |
| 6 | **Cost**: daily cost per tenant | `CostUSD` metric from `llm_cost` lines | ≤ monthly budget ÷ 30 per day | Tenant daily-cost alarm |

<details markdown="1">
<summary><b>Why these targets</b></summary>

- **99.5%** leaves an error budget of ≈ 3.6 hours a month: enough for single-AZ incidents and provider
  throttling bursts, which fallbacks hide only partly. 99.9% needs multi-region model access.
- **Latency targets follow the work done**: the gateway forwards one model call (measured p95 1.9-2.4 s on Gemma);
  an agent turn is several model calls plus tools (measured p50 4.3 s), and API Gateway cuts at 30 s.
- **Quality and safety are SLOs**, not only tests: a model or prompt change that makes answers worse is an
  outage for the user even when every request returns 200.
</details>

## 2. Error budget policy

| Budget left (30 days) | What happens |
|---|---|
| > 50% | Normal releases |
| 25-50% | Releases continue; the top error source gets a ticket this sprint |
| < 25% | Only fixes and reliability work are released until the budget recovers |
| Exhausted | Release freeze except fixes; post-incident review |

Quality and safety SLOs don't have a budget: the release gate blocks any release that breaks them.

## 3. Alarms

All alarms publish to one SNS topic per environment, `llm-ops-<env>-alarms` (KMS-encrypted). Every alarm
description ends with the runbook URL.

```mermaid
flowchart LR
    CW["CloudWatch alarms<br/>(18 per environment)"] --> SNS["SNS topic<br/>llm-ops-&lt;env&gt;-alarms"]
    SNS --> EM["E-mail<br/>(alarm_email)"]
    SNS -.-> CHAT["Slack / Teams<br/>(AWS Chatbot, optional)"]
    SNS -.-> PAGE["Pager<br/>(PagerDuty / Opsgenie, prod)"]
    CW --> DASH["Ops dashboard<br/>llm-ops-&lt;env&gt;"]
```

| Alarm `llm-ops-<env>-…` | Condition | Severity (prod) | Runbook |
|---|---|---|---|
| `<svc>-unhealthy` (api, gateway, agent) | No healthy target for 3 min (both target groups in blue/green) | **SEV1** | [service-down](runbooks/service-down.md) |
| `<svc>-5xx` | > 5 5xx answers in 5 min | SEV2 | [llm-errors](runbooks/llm-errors.md) / [agent-tools](runbooks/agent-tools.md) |
| `<svc>-latency-p95` | p95 above the SLO for 15 min | SEV3 | [latency-and-capacity](runbooks/latency-and-capacity.md) |
| `<svc>-at-max-capacity` | Running tasks at max capacity for 15 min | SEV3 | [latency-and-capacity](runbooks/latency-and-capacity.md) |
| `llm-errors` | > 5 failed model calls in 5 min | SEV2 | [llm-errors](runbooks/llm-errors.md) |
| `llm-latency-p95` | Model-call p95 > 8 s for 15 min | SEV3 | [latency-and-capacity](runbooks/latency-and-capacity.md) |
| `guardrail-blocks` | > 10 blocked agent turns in 15 min | SEV2 (possible attack) | [prompt-injection-alert](runbooks/prompt-injection-alert.md), [guardrail-blocks](runbooks/guardrail-blocks.md) |
| `tool-errors` | Tool / ingestion Lambda errors in two 5-min periods in a row | SEV2 | [agent-tools](runbooks/agent-tools.md) |
| `rds-cpu`, `rds-free-storage` | CPU > 80% for 15 min; < 2 GB free | SEV2 | [service-down](runbooks/service-down.md) |
| `edge-5xx` | > 5 5xx answers at API Gateway in 5 min | SEV2 | [service-down](runbooks/service-down.md) |
| `<tenant>-daily-cost` (cost dashboard) | Tenant cost today > monthly budget ÷ 30 | SEV3 | [cost-spike](runbooks/cost-spike.md) |

Severities and response times are defined in the [runbooks index](runbooks/README.md#severity-and-response).

> [!TIP]
> **Next step for prod: burn-rate alerts.** The current alarms are threshold-based. For SLOs 1 and 3, add
> multi-window burn-rate alarms (e.g. 2% of the 30-day budget in 1 hour, 5% in 6 hours) with CloudWatch metric
> math, so a slow leak pages before the budget is gone and a single bad minute doesn't.

## 4. Dashboards

| Dashboard | Shows | Open |
|---|---|---|
| Ops `llm-ops-<env>` | Per service: requests, 5xx, p50/p95, healthy and running tasks; model calls and latency by alias; guardrail blocks; tool errors; RDS; slowest agent turns with `trace_id` | `make ops-dashboard ENV=<env>` |
| Cost `llm-cost-<env>` | Requests, tokens, model + guardrail cost, cache hits, errors per tenant and model | `make cost-dashboard ENV=<env>` |
| X-Ray traces | One trace per request: agent turn → model calls → tool Lambdas | `make ops-dashboard` (link) |

## Capacity and load test

k6 runs as a one-off Fargate task inside the VPC against the gateway (`make loadtest PROFILE=<profile>`), with a
temporary key capped by a budget. The runner records the gateway's task count every 30 s.

| Profile | Shape | Result (dev, 2026-12-03, model `fast` = Gemma 3 4B) |
|---|---|---|
| smoke | 1 req/s for 1 min | **Pass**: 63 requests, 0% errors, p95 2.0 s, 1 task |
| load | ramp to 5 req/s (2 min), 10 req/s (3 min), hold 5 min | **Fail on errors**: 4,670 requests, p50 0.86 s / p95 4.1 s for successful calls, but 20.9% failed (890 × HTTP 429 from Bedrock, ≈ 86 timeouts while retrying) |
| stress | to 30 req/s | Not run: the `load` profile already found the limit |
| spike | 2 → 25 req/s in 20 s | Not run |

What the `load` run showed:

```mermaid
xychart-beta
    title "Gateway tasks during the load test (desired)"
    x-axis ["18:32", "18:34", "18:36", "18:38", "18:40", "18:41", "18:43"]
    y-axis "tasks" 0 --> 4
    line [1, 1, 1, 1, 2, 2, 3]
```

- **Autoscaling worked as configured**: the gateway asked for a second task about a minute after passing its
  target (5 req/s per task) and a third as the test ended.
- **The limit was upstream**: errors began exactly at ~10 req/s and continued after scale-out. They were Bedrock
  throttling (on-demand quota for the model and/or the guardrail), which more gateway tasks can't fix.
- **Before prod traffic**: request a Bedrock quota increase for the models and the guardrail, or spread `fast`
  over a cross-region inference profile, then re-run `load` and `stress`. The report now includes the gateway's
  own error breakdown by type, so the throttled quota is named.

| Service | Scaling target | Min / max (dev) | Min / max (prod) |
|---|---|---|---|
| API | CPU 60%, 120 requests/min per task | 1 / 4 | 2 / 10 |
| Gateway | CPU 60%, 300 requests/min per task | 1 / 3 | 2 / 10 |
| Agent | CPU 60%, 60 requests/min per task (scale in after 10 min) | 1 / 3 | 2 / 6 |

Blue/green services in prod scale on CPU only (request count per target is per target group, and the active one
alternates).
