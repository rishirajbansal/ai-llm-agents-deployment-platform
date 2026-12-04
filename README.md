# AI LLM Agents Deployment Platform on AWS

**A production-grade reference platform for running LLMs and AI agents on AWS: private by default, governed per
tenant, measured for cost and quality, and released through an eval gate.**

It answers the questions every team asks before putting generative AI in front of customers. Where does our
data go? What will it cost at our volume? How do we know the answers are right? What stops an agent from being
manipulated? How do we change a prompt without breaking production? Each answer is backed by working
infrastructure code and a measured result in this repository.

| | |
|---|---|
| **Cloud** | AWS: Bedrock, ECS Fargate (+ EC2 GPU), Lambda, RDS Postgres + pgvector, ElastiCache, API Gateway, Cognito, WAF, KMS, CloudTrail, GuardDuty, X-Ray |
| **AI stack** | LiteLLM gateway, LangGraph agent, Bedrock Guardrails, AgentCore (optional), vLLM (optional), Titan embeddings |
| **Delivery** | Terraform (one platform module, dev + prod), GitHub Actions with OIDC, ECS blue/green, k6, OpenTelemetry |
| **Docs** | [Documentation site](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/) ([source in `docs/`](docs/README.md)): architecture, security, cost, evals, SLOs, ADRs, runbooks, CI/CD |
| **Explore** | [Interactive architecture explorer](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/architecture-explorer.html): click any component for its code and decision record, or watch a request travel through the system |

---

## What it does

> [!TIP]
> **See it move:** the [interactive architecture explorer](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/architecture-explorer.html) animates five request flows step by step
> (agent turn with human approval, streaming chat, tenant model call, document ingestion, release). Click any of
> its 24 components for what it does, the code behind it and the ADR that explains why.

```mermaid
flowchart LR
    U["Staff user<br/>(Cognito login + MFA)"] --> EDGE["API Gateway + WAF<br/>JWT check, rate limits"]
    APP["Internal apps<br/>(per-tenant keys)"] --> GW

    EDGE --> AG["Support agent<br/>LangGraph on Fargate"]
    EDGE --> API["Chat API<br/>FastAPI, SSE streaming"]

    AG --> GW["LLM gateway<br/>LiteLLM: aliases, budgets,<br/>cache, fallbacks, guardrail"]
    AG --> TOOLS["Tools<br/>1 Lambda + 1 IAM role each"]
    AG --> CK[("Postgres<br/>checkpoints")]
    TOOLS --> KB[("pgvector<br/>knowledge base")]

    GW --> BR["Amazon Bedrock<br/>Gemma 3, Nova 2 Lite"]
    GW --> VLLM["vLLM on GPU<br/>(optional, private)"]
    API --> BR

    classDef edge fill:#fff3e0,stroke:#e65100
    classDef core fill:#e3f2fd,stroke:#1565c0
    classDef data fill:#e8f5e9,stroke:#2e7d32
    class EDGE edge
    class AG,API,GW,TOOLS core
    class CK,KB data
```

Everything runs in **private subnets with no internet route**: AWS services are reached through VPC endpoints,
so prompts and answers never leave the AWS network. Details: [architecture](docs/architecture.md).

## Why it matters: measured results

| Question a client asks | Answer from this platform | Evidence |
|---|---|---|
| What does a request cost? | **$0.81 per 1,000 requests** on Gemma 3 4B with two guardrail checks; the guardrail is ~99% of it | [Cost report](docs/cost-report.md) |
| Small or large model? | Gemma 3 27B costs only **4% more** than 4B here ($838 vs $807 per 1M requests), with equal quality on this set | [Cost report](docs/cost-report.md#benchmark-results) |
| Are the agent's answers right? | **52 / 52** eval questions pass (knowledge, tools, policy, approvals, robustness) | [Evals](docs/evals.md) |
| Can it be manipulated? | **30 / 32** red-team checks pass; neither failure is a bypass (a WAF block and a timeout) | [Security](docs/security.md#5-evidence) |
| How fast is it? | Gateway p50 **0.9 s** / p95 **1.9 s** per model call; agent turn p50 **4.3 s** | [SLOs](docs/slos.md) |
| What breaks first under load? | Bedrock on-demand quotas at ~10 req/s, not the platform: scaling out the gateway doesn't help | [SLOs](docs/slos.md#capacity-and-load-test) |
| How do we ship prompt changes safely? | Same pipeline as code: deploy to dev, **eval + red-team gate**, approval, blue/green with alarm rollback | [CI/CD](docs/cicd.md) |

## Capabilities

<details markdown="1">
<summary><b>Model access and governance</b>: one endpoint, many models, per-tenant control</summary>

- **One OpenAI-compatible endpoint** (LiteLLM) with aliases instead of model IDs: `fast`, `smart`, `agent`,
  `private`. Swap a model in `gateway/config.yaml` without touching any caller.
- **Fallbacks** to a different model version or provider when the primary throttles or fails.
- **Tenants** as LiteLLM teams with virtual keys, monthly budgets, rpm/tpm limits and allowed models
  (`gateway/tenants/tenants.yaml`); counters shared across gateway tasks in Redis.
- **Per-request cost line** (tenant, model, tokens, model cost, guardrail cost, latency) feeding a per-tenant
  CloudWatch dashboard and budget alarms.
- **Optional self-hosted model** (Qwen3 8B on vLLM, ECS on EC2 GPU) for data that must stay on your own
  instances, scheduled to working hours in dev.
</details>

<details markdown="1">
<summary><b>Retrieval and agents</b>: grounded answers, tools with least privilege, human approval</summary>

- **RAG ingestion**: S3 upload → chunking → Titan v2 embeddings → pgvector, triggered by S3 events.
- **LangGraph support agent** with five tools (search docs, customer, orders, tickets, create ticket), each a
  separate Lambda with its own IAM role and argument validation on both sides.
- **Human in the loop**: creating a ticket pauses the run until an approver (Cognito group) approves; checkpoints
  live in Postgres, so the approval can resume on any task.
- **Two hosting options for the same image**: ECS Fargate or Bedrock AgentCore Runtime ([ADR 0006](docs/adr/0006-agent-hosting-fargate-vs-agentcore.md)).
</details>

<details markdown="1">
<summary><b>Security</b>: layered controls mapped to the OWASP Top 10 for LLM Applications</summary>

- Cognito (MFA) → API Gateway JWT authorizer → WAF → internal ALBs; the agent verifies the token again.
- **Bedrock Guardrail on every model call**, input and output: prompt-attack filter, denied topics, PII
  anonymized or blocked.
- KMS customer-managed key, Secrets Manager, RDS IAM authentication, CloudTrail, Bedrock invocation logging,
  GuardDuty, VPC flow logs.
- A red-team set (31 attack cases + a global approval check) that runs before every production release.
</details>

<details markdown="1">
<summary><b>Reliability and operations</b>: traces, alarms, evals, load tests, safe releases</summary>

- OpenTelemetry traces API → agent → gateway → model → tool Lambdas in X-Ray, one `trace_id` per turn.
- Ops dashboard and 18 alarms, each naming its runbook; [runbooks](docs/runbooks/README.md) for the failures
  that actually happen.
- k6 load tests inside the VPC; target-tracking autoscaling per service.
- GitHub Actions with OIDC (no stored keys), Terraform plans on PRs, eval gate, build-once promotion, ECS
  blue/green with automatic rollback, nightly drift detection.
</details>

## Quick start

> [!IMPORTANT]
> Prerequisites: an AWS account with **Bedrock model access** enabled for Gemma 3 and Nova 2 Lite, Terraform
> 1.16.x (the version CI uses; ≥ 1.10 works), AWS CLI v2, Docker with buildx, Python 3.12+, `make` (on Windows: Git Bash or WSL).

```bash
# 1. Tools and tests (no AWS needed)
python3 -m venv .venv && source .venv/bin/activate
make install && make test && make lint

# 2. One-time per AWS account: Terraform state bucket + GitHub OIDC roles (docs/cicd.md)
make ci-bootstrap GITHUB_REPO=<owner>/ai-llm-agents-deployment-platform

# 3. Configure and deploy dev (about 40 minutes for every phase)
cp infra/envs/dev/terraform.tfvars.example infra/envs/dev/terraform.tfvars   # region, model_id
make init ENV=dev                        # first time: commit the .terraform.lock.hcl it creates
make deploy ENV=dev                      # or one phase at a time: make deploy-phase-1 ... deploy-phase-7
make cognito-user ENV=dev EMAIL=you@example.com GROUP=approvers

# 4. Check it
make verify-phase7 ENV=dev               # traces, dashboards, alarms
make evals ENV=dev                       # 52 questions through API Gateway (~$0.30)

# 5. Tear down when you're done (VPC endpoints and RDS bill by the hour)
make destroy ENV=dev
```

`make help` lists every target by section. Step-by-step: [deploy runbook](docs/runbooks/deploy.md).

## What it costs to run

| Environment | Running cost | Notes |
|---|---|---|
| dev, Phases 1-7, no GPU | **≈ $0.40/hour** (~$300/month if left on) | VPC endpoints, 3 ALBs, 3 small Fargate tasks, db.t4g.micro, cache.t4g.micro, WAF |
| + GPU tier (opt-in: `enable_gpu_inference = true`) | + ≈ $200/month | g6.xlarge on weekdays 08:45-20:00 only; needs a G-instance vCPU quota |
| prod (2+ tasks per service, 3 AZs, Multi-AZ data) | ≈ $700-900/month before traffic | sized in `infra/envs/prod/main.tf` |
| Traffic | ≈ $0.81 per 1,000 requests | Gemma 3 4B + guardrail; see the [cost report](docs/cost-report.md) |

Destroy dev after each session: `make destroy ENV=dev` (or one phase: `make destroy-phase-N`).

## Repository layout

```
.
├── infra/
│   ├── bootstrap/        once per account: S3 state bucket, GitHub OIDC provider, CI roles
│   ├── platform/         the whole platform (Phases 1-7) as one module, used by every environment
│   ├── envs/{dev,prod}/  size, protection and switches per environment
│   └── modules/          16 modules: network, ecs-service, gateway data stores, GPU, RAG, tools, agent hosts,
│                         edge (Cognito, API Gateway, WAF), guardrail, security baseline, cost, observability, k6
├── services/             api (FastAPI) · agent (LangGraph) · ingestion · mock-tools · model-weights-sync
├── gateway/              LiteLLM config, tenants, cost logger, DB sign-in (db_auth.py), benchmark
├── evals/                agent eval set · red team · cost model · release gate + baseline
├── mkdocs.yml            documentation site (make docs-serve)
├── loadtests/k6/         load profiles: smoke, load, stress, spike
├── scripts/              verify_phaseN, run_evals, run_redteam, run_loadtest, cost_report, ci/
├── docs/                 architecture (+ interactive explorer) · security · cost · evals · SLOs · CI/CD · ADRs · runbooks
├── .github/              ci.yml · infra.yml · deploy.yml · nightly.yml · docs.yml (GitHub Pages)
└── Makefile              every task, local or in CI
```

## Build history

The platform was built in eight phases, each with its own `make deploy-phase-N` / `verify-phaseN` and an ADR:

| Phase | Delivered | Decision records |
|---|---|---|
| 1. LLM serving basics | Private VPC with endpoints only, streaming FastAPI on Fargate, Bedrock | [0001](docs/adr/0001-no-nat-vpc-endpoints.md), [0002](docs/adr/0002-internal-alb-sse-streaming.md) |
| 2. Model gateway | LiteLLM aliases + fallbacks, tenants, budgets, cache, shared limits | [0003](docs/adr/0003-litellm-gateway-aliases.md), [0004](docs/adr/0004-tenant-keys-postgres-redis.md) |
| 3. Self-hosted inference | vLLM on ECS/EC2 GPU, weights from S3, schedule | [0005](docs/adr/0005-self-hosted-vllm-on-ecs-ec2.md) |
| 4. RAG and the agent | Ingestion, pgvector, tools, LangGraph agent, approvals, AgentCore | [0006](docs/adr/0006-agent-hosting-fargate-vs-agentcore.md) |
| 5. Security | Cognito, API Gateway, WAF, guardrail, KMS, audit, red team | [0007](docs/adr/0007-security-layers.md) |
| 6. Cost engineering | Per-request cost lines, tenant dashboard, model benchmark | [0008](docs/adr/0008-cost-engineering.md) |
| 7. Observability and reliability | Traces, alarms + runbooks, eval suite, load tests | [0009](docs/adr/0009-observability-evals-reliability.md) |
| 8. Package and publish | One platform module for dev + prod, CI/CD with eval gate and blue/green, documentation site and architecture explorer | [0010](docs/adr/0010-one-platform-module-per-environment.md), [0011](docs/adr/0011-cicd-eval-gate-blue-green.md) |

## Using it

A reference implementation: synthetic data only (`data/kb`, `services/mock-tools`). Review every control against
your own requirements before running regulated workloads. Reusing the documents for a client engagement:
[deliverables guide](docs/deliverables.md).
