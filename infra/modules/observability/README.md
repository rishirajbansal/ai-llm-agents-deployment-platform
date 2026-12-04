# observability module

Ops dashboard and alarms for the request path: front door (API Gateway) -> agent -> LiteLLM gateway -> model ->
tool Lambdas -> Postgres / Redis. Traces themselves come from the services (OTel -> ADOT collector sidecar ->
X-Ray, see `infra/modules/ecs-service` `otel_collector_image`); this module charts and alarms on metrics.

- **SNS topic** `<name>-alarms` (KMS), optional e-mail subscription. Every alarm notifies it on ALARM and OK.
- **Metrics from logs** (namespace `LLMPlatform/Ops`): `LLMLatencyMs` (gateway `llm_cost` lines, cache misses,
  per alias and total), `AgentTurns`, `AgentGuardrailBlocks`, `AgentErrors` (Fargate agent log).
- **Alarms** (description names the runbook in `docs/runbooks/`):

| Alarm | Fires when | Runbook |
|---|---|---|
| `<svc>-unhealthy` | no healthy ALB target for 3 min | service-down |
| `<svc>-5xx` | target + ALB 5xx above threshold in 5 min | per service (llm-errors / agent-tools) |
| `<svc>-latency-p95` | ALB p95 above the service SLO for 15 min | latency-and-capacity |
| `<svc>-at-max-capacity` | running tasks at the autoscaling max for 15 min | latency-and-capacity |
| `llm-errors` | failed model calls (gateway `llm_cost` errors) in 5 min | llm-errors |
| `llm-latency-p95` | gateway call p95 above threshold for 15 min | latency-and-capacity |
| `guardrail-blocks` | blocked agent turns in 15 min | guardrail-blocks |
| `tool-errors` | Lambda errors in two 5-min periods in a row | agent-tools |
| `rds-cpu`, `rds-free-storage` | Postgres CPU high / storage low | service-down |
| `api-5xx` | API Gateway 5xx in 5 min | service-down |

- **Dashboard**: header with X-Ray service map and cost dashboard links, alarm status, then one row per hop,
  a table of the slowest agent turns with their `trace_id`, and recent error lines.

The SNS topic uses the platform KMS key, whose policy must let `cloudwatch.amazonaws.com` use it
(`security-baseline` does).
