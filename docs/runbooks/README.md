# Runbooks

Step-by-step procedures for operating the platform. Every CloudWatch alarm names one of these in its
description, so the path from a page to a fix is one click.

## When an alarm fires

```mermaid
flowchart TD
    A["Alarm / report"] --> B{"User impact?"}
    B -- "outage or data risk" --> S1["SEV1 / SEV2<br/>acknowledge in 15 min"]
    B -- "degraded, no data risk" --> S3["SEV3<br/>same business day"]
    S1 & S3 --> R["Open the runbook named in the alarm"]
    R --> D["Diagnose: dashboards, logs, trace_id in X-Ray"]
    D --> M{"Mitigation in the runbook works?"}
    M -- yes --> V["Verify: alarm OK, make verify-phaseN"]
    M -- no --> E["Escalate + roll back the last change<br/>(deploy.yml re-run of the previous commit)"]
    E --> V
    V --> P["Post-incident note: cause, fix, runbook update"]
```

## Alarm → runbook

| Alarm `llm-ops-<env>-…` (or signal) | Runbook |
|---|---|
| `<svc>-unhealthy`, `edge-5xx`, `rds-cpu`, `rds-free-storage` | [Service down](service-down.md) |
| `llm-errors`, `gateway-5xx`, `api-5xx`, HTTP 429 from the gateway (**model throttling**) | [Model calls failing](llm-errors.md) |
| `<svc>-latency-p95`, `llm-latency-p95`, `<svc>-at-max-capacity` | [Latency and capacity](latency-and-capacity.md) |
| `agent-5xx`, `tool-errors` | [Agent and tools](agent-tools.md) |
| `guardrail-blocks` spike from one user or many attack-like prompts | [Prompt-injection alert](prompt-injection-alert.md) |
| `guardrail-blocks` on normal questions | [Guardrail false positives](guardrail-blocks.md) |
| `<tenant>-daily-cost`, unexpected bill | [Cost spike](cost-spike.md) |
| Release gate failed, nightly eval score dropped | [Eval regression](eval-regression.md) |
| `private` route failing, GPU tier not serving | [GPU node not ready](gpu-node-not-ready.md) |

## All runbooks

| Runbook | Covers |
|---|---|
| [Deploy](deploy.md) | Deploying everything or one phase, re-deploying one service, destroying |
| [Service down](service-down.md) | Unhealthy targets, crash loops, missing endpoints/secrets/images, database sign-in |
| [Model calls failing](llm-errors.md) | Bedrock throttling, provider errors, budgets, keys |
| [Latency and capacity](latency-and-capacity.md) | Where time goes in a turn, services at max capacity, autoscaling |
| [Agent and tools](agent-tools.md) | Tool Lambda errors, approvals, checkpoints |
| [Prompt-injection alert](prompt-injection-alert.md) | Suspected attack: contain, assess impact, clean up |
| [Guardrail false positives](guardrail-blocks.md) | Which policy fired, tuning, rolling out a guardrail version |
| [Cost spike](cost-spike.md) | Which tenant/model, why, how to cap it |
| [Eval regression](eval-regression.md) | Gate failures: test or agent, what changed, fix or roll back |
| [GPU node not ready](gpu-node-not-ready.md) | Capacity, quotas, ECS registration, image and weights, vLLM start |
| [Rotate secrets](rotate-secrets.md) | Database password, Redis token, master key |
| [Troubleshooting](troubleshooting.md) | Symptom → cause → fix table for everything else |

## Severity and response

| Severity | Definition | Acknowledge | Update stakeholders | Examples |
|---|---|---|---|---|
| **SEV1** | Platform unavailable, or confirmed data exposure | 15 min | every 30 min | All gateway targets unhealthy; confirmed exfiltration |
| **SEV2** | Major feature broken or security event under investigation | 30 min | every hour | Model calls failing, tool errors, injection attempts |
| **SEV3** | Degraded or at risk, no data impact | same business day | daily | Latency over SLO, capacity ceiling, cost spike |

Response times apply to prod in business hours unless a support agreement says otherwise; dev alarms are
informational.

## Before every incident: what you need

- AWS access to the environment (read-only is enough to diagnose; changes go through CI where possible)
- `terraform output` for the environment (`make tf-outputs ENV=<env>` refreshes them)
- The ops dashboard: `make ops-dashboard ENV=<env>`
- For a specific request: its `trace_id` (in API and agent responses and logs) → X-Ray

## Writing a new runbook

Copy [template.md](template.md). A good runbook starts from the alarm or the symptom, gets to a diagnosis in under
ten minutes, and ends with how to verify the fix and what to record.
