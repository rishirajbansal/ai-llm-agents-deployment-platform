# ADR 0003: LiteLLM gateway on Fargate with `fast` and `smart` aliases

- Status: Accepted
- Date: 2026-11-29

## Context
Services and agents need different models for different jobs, models change several times a year, and Bedrock
throttles per model. Hard-coding model IDs in every service makes upgrades and failover a multi-repo change.

## Decision
Run LiteLLM as its own ECS Fargate service behind an internal ALB. Callers use the OpenAI API with two aliases:
`fast` (Claude Haiku 5.5) and `smart` (Claude Sonnet 5.5), each with a fallback on a different model version after two
retries. `gateway/config.yaml` is the single source of truth; Terraform derives the task role's Bedrock permissions
from it. The image (LiteLLM + config) is built in CI and stored in ECR because tasks have no internet route.

## Alternatives considered
- **Call Bedrock directly from each service**: no extra hop, but model IDs, retries and fallbacks are duplicated.
- **Bedrock intelligent prompt routing**: routes within one model family, but no OpenAI API, no non-Bedrock backends
  (vLLM), no per-key budgets.
- **Shared ALB with path routing**: saves one ALB (~$16/month) but couples deploys and security groups of two services.

## Consequences
- One extra network hop (a few ms) and one more service to run and patch (pin the LiteLLM image).
- Model upgrades and failover changes are one config line and one deploy.
- The master key is an admin key; per-app virtual keys, budgets and spend logs need Postgres (next step).
- `model_group_alias` must not be used: those names bypass fallbacks (seen on LiteLLM 1.111, enforced by a test).
