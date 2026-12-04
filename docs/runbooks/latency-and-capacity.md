# Runbook: slow responses or a service at its capacity limit

**Alarms:** `llm-ops-<env>-<svc>-latency-p95`, `llm-ops-<env>-llm-latency-p95`, `llm-ops-<env>-<svc>-at-max-capacity`
**Symptoms:** p95 above the SLO (API 15 s, gateway 10 s, agent 30 s), API Gateway 503 after 30 s on agent turns,
users report slowness.

## 1. Where is the time going? (3 minutes)
1. Ops dashboard (`terraform output -raw ops_dashboard_url`): which hop is slow? Agent response time high but
   gateway normal = tools or many model calls per turn; gateway high = model.
2. Model latency by alias (gateway logs, cache misses only):
   ```
   filter event = "llm_cost" and status = "success" and cache_hit_n = 0
   | stats pct(latency_ms, 50) as p50, pct(latency_ms, 95) as p95, avg(completion_tokens) as out_tokens, count(*) as n
     by model_group, deployment, bin(5m)
   ```
   Longer answers (more `out_tokens`) are slower by design; a jump at equal tokens is the provider.
3. A slow agent turn end to end: the ops dashboard table "Slowest agent turns" lists `trace_id`s. In X-Ray the
   trace shows `agent.turn` -> each `litellm_request` (model) and `tool.call` span with its duration.

## 2. Capacity: is a service maxed out?
- `<svc>-at-max-capacity`: running tasks have been at `max_capacity` for 15 minutes, so autoscaling can't help.
  - Gateway/API: CPU and requests per task on the dashboard. If CPU is the limit, raise `task_cpu`; if requests
    per task, raise `max_capacity` (dev: gateway 3, API 4, agent 3) in `infra/envs/<env>`, then apply.
  - Agent: turns are long; 60 requests/min per task is its scaling target. Raise `max_capacity`.
- Autoscaling policies (module `ecs-service`): target tracking on CPU (60%) and on ALB requests per task
  (`target_requests_per_task`: gateway 300/min, agent 60/min, API 120/min); scale out after 60 s, scale in
  after 300 s (agent 600 s). Check the scaling activity:
  `aws application-autoscaling describe-scaling-activities --service-namespace ecs --resource-id service/<cluster>/<service>`
- Reproduce before changing numbers: `make loadtest PROFILE=load` (or `stress`) shows when scale-out starts and
  what latency it holds (reports/loadtest-*.md).

## 3. Model side
- Bedrock slow for one model: fallbacks only trigger on errors, not slowness. Move traffic to another alias for a
  while, or lower `max_tokens` for the heavy callers.
- `private` (vLLM) slow: one L4 GPU serves a handful of concurrent requests well; queueing shows as latency. Check
  `make gpu-status`; outside working hours `private` is answered by `fast`.
- Guardrail adds two API calls per model call (before and after). If p95 rose after a guardrail change, compare
  `ttft_ms` vs `latency_ms` in `llm_cost` lines.

## 4. Front door timeout
API Gateway HTTP APIs stop at 30 s. Long agent turns are checkpointed and continue: the caller retries with the
same `thread_id` and gets the finished result. Reduce turns that need many tools, or move long work async.

## Close
p95 back under the SLO for 15 minutes. If you changed scaling or task sizes, run `make loadtest` and keep the
report next to the change.
