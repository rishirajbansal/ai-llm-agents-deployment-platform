# ADR 0010: One platform module, sized and protected per environment

- Status: Accepted
- Date: 2026-12-04

## Context
Until Phase 7 each environment root composed the modules itself: `infra/envs/dev` grew phase by phase
(`main.tf`, `phase4.tf` … `phase7.tf`) while `infra/envs/prod/main.tf` was a copy taken after Phase 3. By Phase 8
prod had drifted: no agent, no Cognito/API Gateway front door, no guardrail, no cost dashboard, no tracing, and
the gateway still read its database password from an older layout. A CI pipeline that promotes the same commit
from dev to prod is only meaningful if both environments run the same infrastructure code.

## Decision
- **`infra/platform` holds the whole platform (Phases 1-7) as one module.** Every module call, secret and
  security-group rule that used to sit in `infra/envs/dev/*.tf` moved there unchanged.
- **Environments only choose, they don't compose.** `infra/envs/<env>/main.tf` configures the provider and
  calls `module "platform"` with:
  - switches: `enable_gpu_inference`, `enable_agent`, `enable_agentcore`, `enable_tracing`, …
  - sizes: `api_service`, `gateway_service`, `agent_service`, `database`, `redis`, `gpu` (objects with dev defaults)
  - one safety switch, `protect_data`: deletion protection (database, ALBs, Cognito), final DB snapshot,
    30-day recovery windows for secrets and the KMS key, no force-delete of images, documents or audit logs
  - `allow_ecs_exec` and `log_retention_days`
- **prod profile:** 2+ tasks per service over 3 AZs, Multi-AZ `db.t4g.medium` with 14-day backups and Performance
  Insights, Redis with a replica and automatic failover, no ECS Exec, 90-day logs and 1-year audit logs, GPU tier
  around the clock when enabled, AgentCore off (the Fargate agent is the production path, ADR 0006), images by
  immutable tag only (a validation rejects `latest`).
- **Account-wide settings are explicit.** GuardDuty and Bedrock invocation logging exist once per account and
  region; `create_guardduty_detector` and `manage_bedrock_invocation_logging` say which environment owns them
  (both `true` when prod has its own account, which is the recommended setup).
- **No resource is replaced in dev.** `infra/envs/dev/moved.tf` maps every old address
  (`module.gateway` → `module.platform.module.gateway`, …), the security module moves its invocation-logging
  resource to `[0]` itself, and the dev defaults reproduce the old values. The Makefile's targeted applies and
  destroys prefix `$(TFM)` (= `module.platform.`).

## Consequences
- A change to the platform reaches dev and prod through the same code; prod can't silently fall behind again.
- The first `terraform plan` in dev after this change must show only moves (`has moved to`) and no
  create/destroy. If it shows replacements, stop: the state was produced by a different copy of the code.
- State addresses are one level deeper (`module.platform.…`); `terraform state` commands and `-target` need the prefix.
- Environment roots stay small, so a third environment (staging, an EU region) is one more folder of choices.
