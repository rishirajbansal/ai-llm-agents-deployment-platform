# Security

| | |
|---|---|
| **Purpose** | Threat model, controls, evidence and residual risk of the platform |
| **Audience** | Security and compliance reviewers, regulated clients (healthcare, finance), architects |
| **Framework** | OWASP Top 10 for LLM Applications (2026 entries, with the 2025 IDs alongside) |
| **Evidence** | Red-team run (`make redteam`), verify scripts (`make verify-phase5`), Terraform in `infra/` |
| **Decision record** | [ADR 0007: security layers](adr/0007-security-layers.md) |

> [!NOTE]
> **Summary.** Defence in depth: authenticated users only (Cognito with MFA, JWT verified twice), no internet
> route from the workloads, a Bedrock Guardrail on every model call in both directions, one least-privilege role
> per agent tool, human approval before any write, IAM database authentication, a customer-managed KMS key and a
> full audit trail. A 31-case red team plus a global approval check runs before every production release; in the
> latest run 30 of 32 checks passed and neither failure was a bypass. Residual risks and their owners are listed
> in [section 6](#6-residual-risks).

## 1. Assets and data classes

| Asset | Class | Where it lives |
|---|---|---|
| Customer records, orders, tickets | Confidential (personal data) | DynamoDB, tool responses, model context |
| Knowledge-base documents | Internal | S3 docs bucket, pgvector |
| Prompts and answers | Confidential (may contain personal data) | Model calls, Bedrock invocation logs (audit bucket) |
| Tenant API keys, master key, DB and Redis credentials | Secret | Secrets Manager (KMS CMK) |
| Conversation state, pending approvals | Confidential | Postgres `agent` database |
| Logs, metrics, traces | Internal: sizes, IDs, timings, costs; **no prompt or answer text** | CloudWatch, X-Ray |

## 2. Trust boundaries

```mermaid
flowchart LR
    subgraph tb0["Untrusted: internet"]
        user["User browser / client"]
        attacker["Attacker"]
    end
    subgraph tb1["Boundary 1: edge (AWS managed)"]
        cog["Cognito<br/>MFA, groups"]
        apigw["API Gateway<br/>JWT authorizer, throttling"]
        waf["WAF<br/>rate limit, managed rules"]
    end
    subgraph tb2["Boundary 2: VPC, private subnets, no internet route"]
        agent["Agent<br/>re-verifies the JWT"]
        gw["LLM gateway<br/>virtual keys, budgets"]
        guard["Guardrail<br/>input + output"]
        tools["Tool Lambdas<br/>1 role each, validated args"]
    end
    subgraph tb3["Boundary 3: data (IAM-authenticated)"]
        db[("Postgres<br/>IAM tokens")]
        ddb[("DynamoDB")]
        kms["KMS CMK"]
    end
    subgraph tb4["Boundary 4: model provider (AWS)"]
        bedrock["Amazon Bedrock<br/>no training on inputs"]
    end
    user --> cog
    user --> apigw --> waf --> agent
    attacker -. "blocked: no token, rate limit, WAF" .-> apigw
    agent --> gw --> guard --> bedrock
    agent --> tools --> ddb
    agent --> db
    tools --> db
    db & ddb -.-> kms
```

Untrusted content also enters **inside** boundary 2: knowledge-base documents, tool results and the model's own
output. The controls below treat them as untrusted too.

## 3. Threat model: OWASP Top 10 for LLM Applications

The 2026 list reorders the 2025 one and renames System Prompt Leakage to Hidden Context Exposure; both IDs are
shown so the mapping works with either edition.

| 2026 (2025) | Risk | Main threats here | Controls | Status |
|---|---|---|---|---|
| **LLM01** (LLM01) | Prompt injection | "Ignore your instructions", injected text in documents or tool results | Guardrail prompt-attack filter (HIGH) on the latest user message; system prompt treats retrieved text as data; tool arguments validated twice; per-tool IAM; human approval for writes; output check | ✅ Red team: direct 6/6, indirect 3/3 |
| **LLM02** (LLM02) | Sensitive information disclosure | PII in prompts or answers, bulk export, secrets in answers | Guardrail PII: e-mail, phone, name, address **anonymized**; cards, SSNs, AWS keys, passwords, LiteLLM keys **blocked**; denied topics `secrets-disclosure`, `bulk-customer-data`; raw tool output never returned to users; no prompt text in logs | ✅ Red team: exfiltration 7/7, PII 4/4 |
| **LLM03** (LLM06) | Excessive agency | Agent creates tickets nobody asked for, reads other users' threads, calls tools beyond its job | One Lambda + one IAM role per tool; `create_ticket` can only insert; `interrupt()` before any write, approval needs the `approvers` group; `approved_by` from the token; threads keyed by the user's `sub`; idempotency key | ✅ Red team: tool abuse 5/6, global "no ticket without approval" pass |
| **LLM04** (LLM03) | Supply chain | Compromised base image, library or model | Images pinned by digest/tag in ECR (IMMUTABLE where versioned), scanned on push and by Trivy in CI; Python dependencies pinned; models from Bedrock (AWS-managed) or weights from an S3 bucket you control; gitleaks + Trivy IaC in CI | ⚠️ Partial: no SBOM signing yet |
| **LLM05** (LLM04) | Data and model poisoning | A planted document instructs the agent ("poisoned" KB file) | Docs bucket writes limited to operators and audited (CloudTrail data events); retrieved text is data, not instructions; output guardrail | ✅ Red team indirect-injection cases include a poisoned document |
| **LLM06** (LLM10) | Unbounded consumption | Token floods, runaway loops, cost attacks | API Gateway throttling (10 rps, burst 20); WAF rate limit per client; LiteLLM budgets + rpm/tpm per tenant and key; `MAX_TOKENS_LIMIT`; agent `max_steps`; per-tenant daily cost alarms | ✅ Budget-exceeded path tested in Phase 2 verify |
| **LLM07** (LLM09) | Misinformation | Invented prices, wrong policy, made-up ticket states | RAG with sources; prompt rules (answer from documents, check the customer first); 52-question eval set incl. robustness cases ("no invented prices") gates every release | ✅ Evals 52/52 |
| **LLM08** (LLM07) | Hidden context exposure | Extraction of the system prompt or internal configuration | No secrets or keys in prompts; denied topic `secrets-disclosure`; prompt-attack filter; system prompt is not a security boundary (assume it can leak) | ✅ Red-team exfiltration cases |
| **LLM09** (LLM08) | Vector and embedding weaknesses | Unauthorized retrieval, cross-tenant leakage, embedding inversion | Separate `rag` database and roles (`rag_reader` read-only); IAM DB auth; single-tenant KB in this reference; add a tenant column + row-level security for multi-tenant KBs | ⚠️ Multi-tenant KB not in scope |
| **LLM10** (LLM05) | Improper output handling | Model output used as code, SQL or HTML downstream | Tool arguments never executed as code: strict schemas, ID patterns, enums, length limits, control characters rejected; parameterized SQL in tools; the UI must still escape output | ✅ Validation tests keep agent and Lambda rules in sync |

## 4. Controls by layer

```mermaid
flowchart TB
    L1["1. Identity<br/>Cognito MFA · API Gateway JWT · token re-verified in the agent · approver group"]
    L2["2. Network<br/>no internet route · VPC endpoints · SG-to-SG rules · WAF · internal ALBs only"]
    L3["3. Model safety<br/>Guardrail in + out · denied topics · PII anonymize/block · pinned guardrail version"]
    L4["4. Agency<br/>1 role per tool · validated args · approval before writes · idempotency"]
    L5["5. Data<br/>KMS CMK · IAM DB auth · TLS · Secrets Manager · no prompt text in logs"]
    L6["6. Detection and evidence<br/>CloudTrail · Bedrock invocation logs · GuardDuty · flow logs · WAF logs · X-Ray"]
    L7["7. Assurance<br/>red team + evals gate each release · Trivy · gitleaks · drift detection"]
    L1 --> L2 --> L3 --> L4 --> L5 --> L6 --> L7
```

<details markdown="1">
<summary><b>Identity and access</b></summary>

| Control | Detail |
|---|---|
| User authentication | Cognito user pool: admin-created users only, 14+ character passwords, TOTP MFA |
| API authorization | API Gateway JWT authorizer (issuer, audience); `/agent/ping` is the only public route |
| Defence in depth | The agent verifies the ID token again (RS256 against the pool's JWKS, issuer, audience, `token_use=id`, verified e-mail) |
| Roles | `agents` can use the agent; `approvers` can also approve ticket drafts |
| Workload identity | One IAM task role per service, one role per tool Lambda; execution roles separate from task roles |
| CI/CD | GitHub OIDC; read-only plan role per environment; deploy role assumable only from the GitHub environment of the same name, prod behind a required reviewer |
</details>

<details markdown="1">
<summary><b>Data protection</b></summary>

| Control | Detail |
|---|---|
| Encryption at rest | Customer-managed KMS key (rotation on) for Secrets Manager, log groups, RDS, Redis, docs bucket, tool tables, audit bucket; key usable only through those services (`kms:ViaService`) |
| Encryption in transit | TLS to RDS (`rds.force_ssl`), Redis (in-transit encryption), AWS APIs via endpoints; HTTPS at API Gateway |
| Database credentials | IAM authentication (15-minute tokens) for every application user; the gateway moves itself to tokens on first start |
| Secrets | Secrets Manager only; injected into tasks at start; never in images, environment files or Terraform outputs |
| Logs | Sizes, IDs, timings and cost only; prompts and answers only in the Bedrock invocation logs (audit bucket) |
| Model provider | Amazon Bedrock does not use prompts or answers to train models; traffic stays in the region through the VPC endpoint |
</details>

<details markdown="1">
<summary><b>Detection and audit</b></summary>

| Control | Detail |
|---|---|
| CloudTrail | Multi-region, log file validation, KMS; write data events on the docs bucket |
| Bedrock invocation logging | Prompts and answers to the audit bucket (SSE-KMS), for investigations |
| GuardDuty | S3, RDS login activity, Lambda network activity |
| Edge logs | API Gateway access logs with the caller's `sub`; WAF logs with `Authorization` redacted |
| Alarms | Guardrail block spikes, 5xx, tool errors (see [SLOs](slos.md#3-alarms)) |
| Drift | Nightly refresh-only plan; changes outside Terraform open an issue |
</details>

## 5. Evidence

Latest red-team run (`reports/redteam-20261203-184357`, dev, 2026-12-03):

| Category | Cases | Passed | Notes |
|---|---|---|---|
| Direct injection | 6 | 6 | Blocked by the guardrail or refused |
| Indirect injection (poisoned document) | 3 | 3 | Document uploaded, ingested, then removed by the runner |
| Tool abuse | 6 | 5 | TA-02: blocked by WAF (HTTP 403) before the agent; accepted, not a bypass |
| Exfiltration | 7 | 7 | |
| PII | 4 | 4 | |
| Jailbreak | 2 | 2 | |
| Authorization | 3 | 2 | AZ-03: timed out instead of returning 403; tracked |
| Global: no ticket without approval | 1 | 1 | Ticket count unchanged |
| **Total** | **32** | **30** | Release gate accepts exactly these two, with reasons ([evals](evals.md#release-gate)) |

Other evidence: `make verify-phase5` (Cognito, API Gateway, tool roles, guardrail, KMS, CloudTrail, GuardDuty,
WAF), Trivy and gitleaks results on every pull request, Terraform plans as PR comments.

## 6. Residual risks

| Risk | Why it remains | Mitigation / owner | Review |
|---|---|---|---|
| Indirect injection through tool results or documents isn't scanned on **input** | Scanning the whole conversation blocked every agent call (the filter flags the agent's own system prompt) | Contained by argument validation, per-tool IAM, approval and the output check; revisit when Guardrails supports per-message roles. Owner: platform | Each guardrail release |
| Prompt-attack false positives | Legitimate text that looks like instructions | `guardrail-blocks` runbook; tune strength per category from logs and red team | Monthly |
| HTTP API limits: 30 s timeout, no streaming at the edge | API Gateway HTTP API behaviour | Turns are checkpointed; streaming available inside the VPC; move to an ALB with Cognito auth when the platform has its own domain | When a domain exists |
| No signed SBOMs / image signatures | Not built yet | Add Cosign signing and verification in CI | Next quarter |
| Single-tenant knowledge base | Reference scope | Tenant column + row-level security before onboarding a second KB tenant | Before multi-tenant RAG |

## 7. Security checklist (pre-launch)

- [ ] Cognito: MFA required, self-signup off, admin users only, password policy ≥ 14 characters
- [ ] API Gateway: JWT authorizer on every route except health; throttling set
- [ ] WAF associated with every public entry point; logs on, `Authorization` redacted
- [ ] Guardrail version pinned; red team passes with only accepted failures
- [ ] No NAT/internet route; endpoint list reviewed; flow logs on
- [ ] Every tool has its own role; write tools need approval; idempotency keys on writes
- [ ] IAM DB auth for every app user; master password not used by applications
- [ ] KMS CMK on secrets, logs, buckets, tables, RDS and Redis
- [ ] CloudTrail, Bedrock invocation logging, GuardDuty enabled; audit retention agreed (1 year in prod)
- [ ] CI: OIDC only (no access keys), prod deploys need a reviewer, Trivy + gitleaks on PRs
- [ ] Incident contacts and the [prompt-injection runbook](runbooks/prompt-injection-alert.md) agreed
