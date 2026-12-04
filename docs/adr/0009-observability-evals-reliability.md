# ADR 0009: Traces through X-Ray, alarms tied to runbooks, evals and load tests as release checks

- Status: Accepted
- Date: 2026-12-03

## Context
Until Phase 6 each service logged on its own: finding why one agent turn was slow meant correlating the agent, the
gateway and a tool Lambda log by timestamps. There were no alarms, no answer-quality check beyond the Phase 4
smoke test, and autoscaling targets had never been tested under load. The VPC has no internet route, so any
telemetry has to leave through VPC endpoints.

## Decision
- **Traces: OpenTelemetry in the apps, an ADOT collector sidecar per ECS task, AWS X-Ray as the backend.**
  - API and agent: OTel SDK with FastAPI, httpx and botocore instrumentation (`app/tracing.py`), X-Ray trace IDs,
    W3C + X-Ray propagation. Custom spans for the agent turn and each tool call; the turn's `trace_id` is returned
    to the caller and logged.
  - Gateway: LiteLLM's built-in `otel` callback; it joins the caller's trace from the `traceparent` header. Prompt
    and answer text stay off spans (`OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT=NO_CONTENT`).
  - Tool and ingestion Lambdas: active tracing; the agent's botocore span passes the X-Ray header, so they join.
  - Collector: `awsxray` exporter over the `xray` interface endpoint; the image is mirrored into ECR
    (`make otel-image`) because tasks can't pull from public registries. Selected span attributes become X-Ray
    annotations (searchable: agent status, tool name, model).
  - Not traced: AgentCore Runtime (no sidecar; its own observability needs CloudWatch Transaction Search) and the
    Bedrock service internals (the model call is one client span).
- **Alarms only where someone has to act, each naming its runbook** (`infra/modules/observability`): unhealthy
  targets, 5xx, p95 over the SLO, service at max capacity, model-call errors and p95, guardrail block spikes, tool
  Lambda errors, Postgres CPU/storage, API Gateway 5xx. One SNS topic (KMS). Five runbooks cover the failures we
  actually had or expect: model errors, service down, latency/capacity, guardrail blocks, agent/tool failures.
- **Evals as a gate:** 52 questions with expected answers (`evals/agent`), through API Gateway as a real user:
  knowledge base, tool facts from seeded data, policy + tool combinations, ticket approval (drafts are rejected),
  and robustness (unknown customers, out of scope, no invented prices). Deterministic regex checks decide pass/fail;
  an optional LLM judge (Bedrock) adds a second opinion. Below 80% overall or 60% in a category fails.
- **Load tests inside the VPC:** k6 as a one-off Fargate task (`infra/modules/loadtest`) against the gateway's
  internal ALB, with arrival-rate profiles (smoke, load, stress, spike) and a temporary key with a budget cap. The
  runner records the gateway's task count every 30 s, so a report shows whether autoscaling kept up.
- **Autoscaling** stays target tracking (CPU 60% and ALB requests per task), with per-service targets: gateway
  300 requests/min per task (a proxy waiting on Bedrock), agent 60/min (long turns; scale in after 10 min), API
  120/min. Scale out after 60 s. Max capacity alarms show when the ceiling, not the policy, is the limit.

## Consequences
- One `trace_id` connects the agent turn, every model call (with model and token attributes) and every tool Lambda.
- Each ECS task carries a ~64 MB collector sidecar. Every request is traced (OTel's default parent-based
  always-on sampler): X-Ray costs $5 per million traces recorded, plus the `xray` endpoint (~$15/month in 2 AZs).
  At higher volume set `OTEL_TRACES_SAMPLER=parentbased_traceidratio` and `OTEL_TRACES_SAMPLER_ARG=0.1`.
- Spans never hold prompts or answers; logs and traces hold sizes, IDs and timings only.
- Evals and load tests cost real money per run (model calls + guardrail): about $0.30 per eval run (2-4 model calls per turn, each with two guardrail checks) and about $4
  per `load` profile. They run on demand, not in CI (CI runs their unit tests).
- Regex checks are brittle to wording: a failing eval needs a look at the answer before blaming the agent. The
  report lists the answer start and the trace for each failure.
