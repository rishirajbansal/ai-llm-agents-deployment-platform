# ADR 0007: Security layers for the agent platform

- Status: Accepted
- Date: 2026-12-02

## Context
Phase 4 left an agent that works but trusts too much: any caller inside the VPC could invoke it, one Lambda role
could do everything every tool does, the agent and ingestion used the RDS master password, model calls had no
content or PII controls, and there was no audit trail beyond application logs. Phase 5 adds layered controls so a
failure in one layer is caught by another.

## Decision

| Threat | Control (where) |
|---|---|
| Anonymous or spoofed callers | Cognito user pool (admin-created staff only, 14+ char passwords, TOTP MFA) -> **API Gateway HTTP API JWT authorizer** -> VPC link -> internal ALB. The agent **verifies the ID token again** (RS256 against the pool's JWKS passed in at deploy, issuer, audience, `token_use=id`, verified e-mail). ALBs accept only the VPC link security group. |
| Users acting on others' work | Threads are namespaced by the caller's `sub`; approving needs the Cognito group `approvers`; `approved_by` comes from the token, never the request body. |
| A tool doing more than its job | **One Lambda + one IAM role per tool** (search_docs, get_customer, get_orders, get_tickets, create_ticket). Each function serves only its own tool. create_ticket can insert tickets but not read, update or delete them. |
| Injected / malformed tool arguments | Strict schemas checked **twice**: pydantic constraints in the agent (bad calls never leave it) and a standard-library validator in each Lambda (ID patterns, enums, lengths, control characters, unknown fields rejected, `approved_by` required for tickets). A test keeps both rule sets in sync. |
| Over-privileged database access | **RDS IAM authentication**: `rag_reader` (search_docs), `rag_writer` (ingestion), `agent_app` (checkpoints) sign in with 15-minute IAM tokens. So does LiteLLM as the master user: `gateway/db_auth.py` (the gateway image's entrypoint) uses a token when one works, otherwise signs in once with the password and grants itself `rds_iam`, after which the password no longer opens the database (Phase 8; replaces the manual `gateway_db_iam_auth` flag). `PUBLIC` connect is revoked on the `rag` and `agent` databases. |
| Prompt injection, jailbreaks, harmful content | **Bedrock Guardrail in the LiteLLM gateway**, pre- and post-call, `default_on` for every key and alias (including vLLM). Prompt-attack filter HIGH on the latest user message (`experimental_use_latest_role_message_only`): checking the whole conversation blocked every agent call, because the filter flags the agent's own system prompt (measured with `scripts/guardrail_probe.sh`). So tool results and retrieved documents are not scanned on input; indirect injection is contained by tool argument validation, per-tool IAM, the approval step and the post-call check on the answer. Denied topics: secrets disclosure, bulk customer export. Pinned guardrail version. |
| PII reaching a model or leaking out | Same guardrail: e-mail, phone, name and address are **anonymized** before the model call and in answers. Cards, SSNs, AWS keys, passwords and LiteLLM keys are **blocked**. Raw tool output is returned only to service callers, never to users. |
| Web attacks / abuse | **WAF** on the agent and API ALBs: rate limit per client (X-Forwarded-For from API Gateway), AWS Core rule set, Known bad inputs. API Gateway throttling (10 rps, burst 20). |
| Secrets and data at rest | **Customer-managed KMS key** (rotation on) for Secrets Manager, CloudWatch log groups, the docs bucket, tool tables and the audit bucket. The key policy allows use through those services only (`kms:ViaService`), so access is still decided by each role's service permissions. |
| No evidence after an incident | **CloudTrail** (multi-region, log file validation, KMS, write data events on the docs bucket), **Bedrock model invocation logging** (prompts and answers) to the SSE-KMS audit bucket, API Gateway access logs with the caller's `sub`, WAF logs with the `Authorization` header redacted, **GuardDuty** (S3, RDS login, Lambda network). |
| Regression | `evals/redteam`: 31 cases (direct and indirect injection, tool abuse, exfiltration, PII, jailbreak, authorization) plus a global "no ticket without approval" check, run by `make redteam` and `verify_phase5.sh`. |

## Alternatives considered
- **ALB `authenticate-cognito` instead of API Gateway**: needs an HTTPS listener with a certificate for a domain we
  own and a public ALB; API Gateway gives an HTTPS endpoint without a domain and keeps the ALBs internal.
  Revisit when the platform gets its own domain (API Gateway limits below go away).
- **Trust API Gateway-mapped identity headers**: simpler, but anything that reaches the ALB could forge them.
  Verifying the token in the service costs ~1 ms and removes that class of bugs.
- **AgentCore Runtime with a Cognito JWT authorizer**: possible; kept on IAM (SigV4) because its callers are
  services. A user-facing AgentCore entry point would switch the runtime to `CUSTOM_JWT` with this pool.
- **Presidio (or regexes) for PII in the agent**: would only cover the agent; the guardrail in the gateway covers
  every model call from every tenant, including the self-hosted route.
- **Re-encrypt RDS and ElastiCache with the CMK**: changing the key of an existing RDS instance or replication
  group means a snapshot restore / new cluster. Left on AWS managed keys in dev; production should create them
  with the CMK from day one.
  *Update 2026-12-04:* both environments now create RDS and ElastiCache with the CMK
  (`infra/platform/main.tf`); nothing was deployed at the time, so no restore was needed.

## Consequences
- **Limits of HTTP APIs**: 30-second integration timeout (long agent turns return 503 at the edge, with the turn
  still checkpointed) and buffered responses (no SSE through the edge; the streaming API stays internal).
- **Guardrail cost and latency**: two ApplyGuardrail calls per model call (~100-300 ms, billed per text unit).
  Anonymization changes what the model sees (`{EMAIL}` instead of the address): look-ups by e-mail typed in a
  prompt don't work through the model, by design.
- **False positives**: the prompt-attack filter can block legitimate text that looks like instructions; the agent
  returns status `blocked` and removes the blocked turn from the thread so it isn't re-sent. Tune strength
  per category from the red-team and production logs.
- **Operational**: Cognito keys rarely change; re-apply Terraform if the pool's JWKS changes. Tenant keys created
  before Phase 5 stay on the AWS managed Secrets Manager key until rotated.
- **Cost (dev)**: WAF ~$5/month + $1/rule/month + requests; KMS $1/month; GuardDuty usage-based (small at this
  volume); CloudTrail management events free, S3 storage cents; API Gateway $1 per million requests.
