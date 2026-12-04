# Runbook: deploy

## Deploy
Everything, in phase order (one image tag for the whole run):
```bash
terraform -chdir=infra/envs/dev init -upgrade
make deploy ENV=dev
```
Or one phase at a time (each builds what it needs, applies its own modules, runs its post-deploy steps):

| Command | Phase | Builds | Post-deploy |
|---|---|---|---|
| `make deploy-phase-1` | LLM serving basics and Bedrock | API image | wait for the API service |
| `make deploy-phase-2` | Model gateway: LiteLLM, tenant keys, budgets, cache | gateway image | wait, `gateway-tenants` |
| `make deploy-phase-3` | Self-hosted inference on GPU (vLLM) | vLLM + weights-sync images, weights | skipped unless `enable_gpu_inference = true` |
| `make deploy-phase-4` | RAG and the agent (Fargate + AgentCore) | ingestion + tools zips, agent image | wait, tenant keys, `kb-upload` |
| `make deploy-phase-5` | Security | - (full apply) | wait for all services; then `make cognito-user` |
| `make deploy-phase-6` | Cost engineering: cost logging + per-tenant dashboard | gateway image | wait for the gateway; then `make cost-benchmark` |
| `make deploy-phase-7` | Observability: traces, ops dashboard + alarms, k6 runner | collector mirror, k6, API, gateway, agent images (full apply) | wait for all services; then `make evals`, `make loadtest` |

Image tags actually pushed are recorded in `infra/envs/<env>/images.auto.tfvars` (git-ignored) and Terraform reads
them automatically, so phases can be re-run separately and `make plan` / `make apply` always use existing images.
The config is cumulative: when a phase depends on resources of a later one (the KMS key, the VPC link security
group), Terraform creates just those. If an account already has a GuardDuty detector, set
`create_guardduty_detector = false` in `terraform.tfvars` before Phase 5.

Then: `make cognito-user ENV=dev EMAIL=you@example.com GROUP=approvers` and `make verify-phase1` ... `verify-phase7`.

## Re-deploy one service
`make api-image`, `make gateway-image` or `make agent-image` (records the new tag), then `make apply`.

## Rollback
The ECS circuit breaker rolls back failed deployments automatically. To roll back manually,
redeploy a previous tag: `make apply ENV=dev TAG=<previous-sha>`.

## Tear down (dev)
```bash
make destroy ENV=dev
```
With Phase 4 (AgentCore in VPC mode) the first destroy usually stops at the runtime's security group or a
subnet: "Network interface is in use by another service and is of type agentic_ai". AgentCore removes those
network interfaces itself, up to 8 hours after the runtime is deleted, and they can't be detached manually.
Everything billable is already gone at that point (the leftover security group / subnets / VPC are free).
Finish later with `make destroy-finish ENV=dev` (checks the interfaces are gone, then destroys the rest).

## Destroy one phase

All phases share one Terraform state, so a phase goes together with what is built on it. Each command shows
the plan and asks first; `terraform.tfvars` is not changed, so `make deploy-phase-N` brings the phase back.

| Command | Removes | Keeps / notes |
|---|---|---|
| `make destroy-phase-7` | Ops dashboard, alarms, k6 runner, collector sidecars, xray endpoint | Services restart without the sidecar; Lambda tracing stays |
| `make destroy-phase-6` | Cost dashboard, metric filters, tenant cost alarms | The gateway keeps writing `llm_cost` lines |
| `make destroy-phase-5` | WAF, CloudTrail, Bedrock invocation logging, GuardDuty | KMS key, audit bucket, Cognito, API Gateway, guardrail (earlier phases use them) |
| `make destroy-phase-4` | RAG ingestion (+ KB bucket), tool Lambdas + tables, agent, AgentCore, their DB rules, VPC endpoints, API Gateway routes, WAF association | May stop on AgentCore `agentic_ai` network interfaces: run it again later (up to 8 h) |
| `make destroy-phase-3` | GPU tier: vLLM service, instances, weights bucket, its ECR repos | Gateway gets a new task definition; route `private` falls back to `fast` |
| `make destroy-phase-2` | Phases 4 and 3, then LiteLLM, its database (keys, teams, spend), Redis, secrets | |
| `make destroy-phase-1` | Phases 4, 3, 2, then the API service and the VPC (API Gateway + WAF with them) | KMS key, audit bucket, Cognito, guardrail |
| `make destroy` | Everything | |

