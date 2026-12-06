# Ground-Up AI Platform

### Secure, cost-controlled infrastructure for LLMs and AI agents on AWS, from architecture to production

[![CI](https://github.com/rishirajbansal/ai-llm-agents-deployment-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/rishirajbansal/ai-llm-agents-deployment-platform/actions/workflows/ci.yml)
[![Infra plan](https://github.com/rishirajbansal/ai-llm-agents-deployment-platform/actions/workflows/infra.yml/badge.svg)](https://github.com/rishirajbansal/ai-llm-agents-deployment-platform/actions/workflows/infra.yml)
[![Docs](https://github.com/rishirajbansal/ai-llm-agents-deployment-platform/actions/workflows/docs.yml/badge.svg)](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

**A production-grade, reusable platform for running LLMs and AI agents on AWS: private by default, governed per
tenant, measured for cost and quality, and released only through an automated eval and red-team gate.**

The whole platform is defined in this repository and deploys with a single command: the infrastructure
(Terraform), the delivery pipelines (GitHub Actions), the agent and model-gateway services (Python), and the
documents your architects, security, finance and operations teams need. It can be rebuilt, reviewed and audited
at any time, and every number in this README was measured on the running platform.

> [!NOTE]
> **Already have an AI application? Plug it in.** The platform isn't tied to the included support assistant. Any
> existing AI-enabled application, agent or API can run on it and get its deployment and release management:
>
> - **Model access:** point the application at the gateway's OpenAI-compatible endpoint to get budgets,
>   fallbacks, guardrails, cost tracking and tracing. For apps using an OpenAI-compatible client this is usually
>   just a new base URL and key.
> - **Hosting:** run its container as another service on the platform (ECS Fargate behind the private load
>   balancers and the protected edge), or in place of the included agent.
> - **Release automation:** reuse the pipeline as it is: build once, deploy to dev, check quality and safety with
>   *your* eval questions and attack cases, approve, then release to production with blue/green and automatic
>   rollback.
> - **Operations:** the same alarms, dashboards, traces and runbooks cover it from day one.
>
> See [using it as a framework](#using-it-as-a-framework-for-new-projects) for exactly what to change.

| | |
|---|---|
| **Documentation site** | [rishirajbansal.github.io/ai-llm-agents-deployment-platform](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/) |
| **Interactive architecture** | [Architecture explorer](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/architecture-explorer.html): click any of 24 components for its code and decision record, or watch five request flows animate |
| **Cloud** | AWS: Bedrock, ECS Fargate + EC2 GPU, Lambda, RDS Postgres + pgvector, ElastiCache Redis, DynamoDB, S3, API Gateway, Cognito, WAF, KMS, CloudTrail, GuardDuty, X-Ray |
| **AI stack** | LiteLLM gateway, LangGraph agent, MCP tools (Bedrock AgentCore Gateway), Bedrock Guardrails, vLLM, Titan embeddings |
| **Delivery** | Terraform (one platform module, dev + prod), GitHub Actions with OIDC, ECS blue/green, k6, OpenTelemetry |

---

## Contents

- [Project summary](#project-summary)
- [Business uses](#business-uses)
- [Why this project exists](#why-this-project-exists)
- [Results at a glance](#results-at-a-glance)
- [Architecture](#architecture)
- [How it works: functional overview](#how-it-works-functional-overview)
- [Features](#features)
- [Capabilities: what you can do with it](#capabilities-what-you-can-do-with-it)
  - [Capabilities in detail](#capabilities-in-detail)
- [Components and services provided](#components-and-services-provided)
- [Additional benefits](#additional-benefits)
- [Cost-benefit analysis](#cost-benefit-analysis)
- [Using it as a framework for new projects](#using-it-as-a-framework-for-new-projects)
- [CI/CD pipelines](#cicd-pipelines)
- [Monitoring and early warning](#monitoring-and-early-warning)
- [Documentation set](#documentation-set)
- [Quick start](#quick-start)
- [Repository layout](#repository-layout)
- [Build history](#build-history)
- [Status and scope](#status-and-scope)
- [Work with me](#work-with-me)
- [License](#license)

---

## Project summary

A complete, open-source platform for running large language models and AI agents in production on AWS. It gives
every team and application one secure, metered door to AI models, an AI agent that can look up data and draft
actions under human approval, answers grounded in company documents, and an optional private model for data that
must stay in-house. Everything is built as code with Terraform, released through a pipeline that blocks any
version failing quality or attack tests, and monitored with traces, alarms and runbooks from day one.

## Business uses

The platform is the foundation for any product or internal tool where people or applications need answers and
actions from AI, with the company's own data, under the company's rules:

| Business use | What it delivers |
|---|---|
| **Customer support assistant** (the included reference use) | Faster, consistent answers for support staff; tickets drafted for them and approved by a human |
| **Internal knowledge assistant** | Policies, manuals and runbooks answered in seconds, with the source document named |
| **Company-wide AI gateway** | Every team gets metered, budgeted access to approved models through one endpoint, instead of scattered API keys |
| **Private AI for sensitive data** | Prompts for regulated data handled on self-hosted models inside your own network |
| **AI features inside a SaaS product** | Per-customer (tenant) keys, budgets and cost reporting, ready for usage-based pricing |
| **Back-office agents** | Agents that look things up in business systems and prepare actions, with a person approving every change |

### Example: a support request, end to end

*Acme Networks* is a fictional company that sells routers and smart-home devices; the platform ships with its
knowledge base, 40 customers and their orders, all synthetic. A support agent types:

> "Customer C0001 reports that the Edge Router X1 from order O1002 arrived damaged. Draft a support ticket."

| Step | What happens | Business value |
|---|---|---|
| 1. Sign-in and checks | The agent signs in (MFA in prod); the request passes the firewall, rate limits and the AI guardrail | Only staff, only safe input |
| 2. Facts, not guesses | The assistant looks up customer C0001 and order O1002 in the order system | No invented data: answers come from records |
| 3. Policy applied | It searches the knowledge base for the warranty and support-plan rules and names the documents it used | Consistent decisions that follow company policy |
| 4. Ticket drafted | It drafts a ticket with the right priority and stops: **nothing is created yet** | Routine work done for the agent in seconds |
| 5. Human approval | A user in the approvers group reviews the draft and approves it; only then is the ticket created, recording who approved it | Accountability; the AI can't act on its own |
| 6. Recorded | The turn is traced end to end, and its cost (model + guardrail) is logged against the team's budget | Every answer can be audited and every cent attributed |

The same flow, with your documents, systems and rules in place of Acme's, is what the
[framework section](#using-it-as-a-framework-for-new-projects) shows how to build.

## Why this project exists

Putting generative AI in front of customers or employees raises the same questions in every organisation, and a
prototype answers none of them:

| The question | How this platform answers it |
|---|---|
| **Where does our data go?** | Private subnets with no internet route. Models are reached through VPC endpoints, so prompts and answers never leave the AWS network. An optional self-hosted model keeps sensitive data on your own instances. |
| **What will it cost at our volume?** | Every model call writes its own cost line (tokens, model, guardrail, tenant). A benchmark and cost model turn that into cost per request and per month at any volume. |
| **How do we know the answers are right?** | A 52-question eval set scores the agent on knowledge, tool use, policy, approvals and robustness, and a release can't reach production if the score drops. |
| **What stops the agent being manipulated?** | Layered controls mapped to the OWASP Top 10 for LLM Applications, a guardrail on every model call, least-privilege tools, human approval before any write, and a red team that runs before every release. |
| **How do we change a prompt or a model safely?** | Prompts, model routing and tools live in the repository and go through the same pipeline as code: dev, eval gate, approval, blue/green with automatic rollback. |
| **Who pays for what?** | Each team or application is a tenant with its own key, budget, rate limits and allowed models, with a per-tenant cost dashboard and budget alarms. |

**Who it's for:** platform and DevOps teams building an internal AI platform, product teams adding an AI
assistant or agent to their SaaS, regulated businesses that need privacy and audit trails, and leaders who need
cost and risk numbers before they approve a launch.

## Results at a glance

| Question | Measured answer | Evidence |
|---|---|---|
| Cost per request | **$0.81 per 1,000 requests** (Gemma 3 4B with two guardrail checks); the guardrail is ~99% of it | [Cost report](docs/cost-report.md) |
| Small or large model? | Gemma 3 27B costs only **4% more** than 4B ($838 vs $807 per 1M requests) at equal quality | [Benchmark](docs/cost-report.md#benchmark-results) |
| Answer quality | **52 / 52** agent eval questions pass | [Evals](docs/evals.md) |
| Resistance to attacks | **30 / 32** red-team checks pass; neither failure is a bypass (a WAF block and a timeout) | [Security](docs/security.md#5-evidence) |
| Speed | Gateway p50 **0.9 s** / p95 **1.9 s** per model call; agent turn p50 **4.3 s** | [SLOs](docs/slos.md) |
| Limits under load | The Bedrock on-demand quota (~10 req/s) is reached before the platform's own limits | [Load test](docs/slos.md#capacity-and-load-test) |
| Code quality | **184** unit tests, lint, Terraform validation and security scans on every pull request | [CI/CD](docs/cicd.md) |

## Architecture

> [!TIP]
> **See it move:** the [interactive architecture explorer](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/architecture-explorer.html)
> animates an agent turn with human approval, a streaming chat, a tenant model call, document ingestion and a
> release, step by step. Click any component for what it does, the code behind it and the decision that explains it.

```mermaid
flowchart LR
    U["Staff user<br/>(Cognito login + MFA)"] --> EDGE["API Gateway + WAF<br/>JWT check, rate limits"]
    APP["Internal apps<br/>(per-tenant keys)"] --> GW

    EDGE --> AG["Support agent<br/>LangGraph on Fargate"]
    EDGE --> API["Chat API<br/>FastAPI, SSE streaming"]

    AG --> GW["LLM gateway<br/>LiteLLM: aliases, budgets,<br/>cache, fallbacks, guardrail"]
    AG --> TOOLS["Tools<br/>1 Lambda + 1 IAM role each<br/>(MCP via AgentCore Gateway)"]
    AG --> CK[("Postgres<br/>checkpoints")]
    TOOLS --> KB[("pgvector<br/>knowledge base")]
    TOOLS --> DDB[("DynamoDB<br/>customers, orders, tickets")]

    GW --> BR["Amazon Bedrock<br/>Gemma 3, Nova 2 Lite"]
    GW --> VLLM["vLLM on GPU<br/>(optional, private)"]
    API --> BR

    classDef edge fill:#fff3e0,stroke:#e65100
    classDef core fill:#e3f2fd,stroke:#1565c0
    classDef data fill:#e8f5e9,stroke:#2e7d32
    class EDGE edge
    class AG,API,GW,TOOLS core
    class CK,KB,DDB data
```

Every workload runs in **private subnets with no NAT gateway and no internet route**; AWS services are reached
through VPC endpoints. Full views (context, components, network, request flows, data stores, failure handling):
[architecture document](docs/architecture.md).

## How it works: functional overview

| Who | What they can do | Rules the platform enforces |
|---|---|---|
| **Support staff** (`agents` group) | Ask policy and troubleshooting questions; look up customers, orders and tickets; have tickets drafted | Sign-in required; each conversation belongs to the person who started it; one customer at a time |
| **Approvers** (`approvers` group) | Everything staff can do, plus approve or reject the ticket drafts in their conversations | A ticket is created only after approval, with the approver's identity from the login, never from the request. A shared approval queue across users is a planned extension |
| **Applications and teams** (tenants) | Call AI models through one OpenAI-compatible API with their own key | Monthly budget, requests and tokens per minute, and the list of models each key may use |
| **Knowledge owners** | Add, update or remove documents in the knowledge base | Changes are picked up automatically; unchanged files are skipped; every upload is audited |
| **Platform team** | Add tenants, switch models, change the agent's prompt or tools, deploy | Every change goes through a pull request, tests, the eval and red-team gate, and approval for production |
| **On-call engineers** | Receive alerts, open dashboards and traces, follow runbooks | Each alarm names the runbook that resolves it |

**What the support assistant can do** (its tools):

| Tool | Does | Business rule |
|---|---|---|
| Search knowledge base | Finds the relevant passages in policies and guides | Answers name the documents used; text inside documents is treated as data, never as instructions |
| Look up customer | Name, plan, country, customer since | Only the customer being discussed |
| Look up orders and tickets | Order status, items, totals; open tickets | Read-only |
| Draft ticket | Prepares subject, body and priority from the support-plan rules | Never creates anything; waits for an approver |
| Create ticket | Writes the approved ticket | Approved drafts only; created once, never overwritten |

**Model routes** callers choose by name, not by model ID:

| Route | Used for | Model today (fallback) |
|---|---|---|
| `fast` | Short, high-volume answers | Gemma 3 4B (Nova 2 Lite) |
| `smart` | Harder reasoning | Gemma 3 12B (Gemma 3 27B) |
| `agent` | Tool use by the support assistant | Nova 2 Lite (`smart`) |
| `private` | Sensitive data that must stay on your own instances | Qwen3 8B on your GPUs (`fast`, removable for strict residency) |

## Features

| Feature | What it means for the business | Result |
|---|---|---|
| **One governed AI gateway** | Every team and application reaches AI through one controlled entry point, with its own key and budget | No scattered API keys; spend capped per team; models switched centrally without touching applications |
| **Answers grounded in your documents** | The assistant answers from your policies and manuals, and says which documents it used | 24 of 24 knowledge questions answered correctly in the eval set |
| **AI that acts, with a human in charge** | The agent looks up records and prepares work; a person approves anything that changes data | Routine work automated without giving AI unchecked authority |
| **Private by design** | Prompts and answers stay inside your AWS network; sensitive work can run on your own GPUs | No internet route from the workloads; no third-party data path |
| **Protection against misuse** | Attempts to manipulate the AI, leak data or misuse tools are filtered and logged | 30 of 32 red-team checks pass, and neither failure is a bypass |
| **Cost you can see and control** | Every AI call is priced, per team and per model, with alerts before a budget runs out | $0.81 per 1,000 requests measured; chargeback-ready reports |
| **Quality checked before every release** | A release reaches production only if answer quality and safety haven't dropped | 52 of 52 eval questions pass; regressions stop the release automatically |
| **Safe, reversible releases** | New versions start beside the old one and switch back automatically if errors rise | Releases without downtime and without manual rollback |
| **Early warning and fast diagnosis** | Problems raise alerts with a runbook attached; every request can be traced end to end | Issues found before users report them; faster fixes ([monitoring](#monitoring-and-early-warning)) |
| **Ready for audit** | Who did what, which model answered, and every infrastructure change are recorded | Evidence for security reviews and compliance |
| **Reusable foundation** | Swap models, documents, tools and rules for a new project instead of starting over | Weeks of platform work already done and measured |

## Capabilities: what you can do with it

| You want to... | How the platform does it |
|---|---|
| Give every team safe, metered access to LLMs | Issue a tenant key with a budget, limits and allowed models; they call one OpenAI-compatible endpoint |
| Answer questions from your own documents | Drop files in the docs bucket; ingestion indexes them and the assistant names the documents it used |
| Let an agent act on business systems safely | Add a tool as a Lambda with its own role; writes wait for a human approver |
| Keep sensitive prompts off third-party infrastructure | Route them to the `private` alias (self-hosted vLLM), inside your VPC |
| Compare models on cost and quality | Run the benchmark and eval set against any alias, with results in dollars and pass rates |
| Change a prompt or model without fear | Merge it; the pipeline deploys to dev, runs evals and the red team, and stops on a regression |
| Prove controls to security and auditors | Show the OWASP mapping, the red-team report, CloudTrail and the invocation logs |
| Know what every tenant costs | Open the cost dashboard, or query the `llm_cost` lines |
| Run it in production | Deploy the prod environment: multi-AZ, larger sizes, blue/green, deletion protection |

### Capabilities in detail

<details markdown="1" open>
<summary><b>Model access and governance</b>: one endpoint, many models, control per tenant</summary>

- **One OpenAI-compatible endpoint** (LiteLLM) with aliases instead of model IDs: `fast`, `smart`, `agent`,
  `private`. Swapping a model is one line in `gateway/config.yaml`; no caller changes.
- **Retries and fallbacks** to another model when the primary throttles or fails.
- **Tenants** with virtual keys, monthly budgets, requests- and tokens-per-minute limits and allowed models
  (`gateway/tenants/tenants.yaml`), with counters shared across all gateway tasks.
- **Opt-in response cache**, namespaced per tenant.
- **Self-hosted model** (Qwen3 8B on vLLM, EC2 GPU), scheduled to working hours, for data that must stay on your
  own instances.
</details>

<details markdown="1">
<summary><b>Retrieval and agents</b>: grounded answers, least-privilege tools, human approval</summary>

- **RAG ingestion**: S3 upload → chunking → Titan v2 embeddings → pgvector, triggered automatically by S3 events.
- **LangGraph support agent** with tools to search the knowledge base, look up customers, orders and tickets,
  and draft tickets.
- **Least-privilege tools**: each tool is its own Lambda with its own IAM role; arguments are validated in the
  agent and again in the tool.
- **MCP tools**: on Bedrock AgentCore, the same tools are served through an AgentCore Gateway (Model Context
  Protocol) with IAM authorization.
- **Human in the loop**: creating a ticket pauses the agent until an approver approves it; the conversation is
  checkpointed in Postgres, so any task can resume it.
- **Two hosting options for one agent image**: ECS Fargate or Bedrock AgentCore Runtime.
</details>

<details markdown="1">
<summary><b>Security</b>: layered controls mapped to the OWASP Top 10 for LLM Applications</summary>

- Cognito login (MFA in prod) → API Gateway JWT check → WAF → internal load balancers; the agent verifies the
  token again.
- **Bedrock Guardrail on every model call**, input and output: prompt-attack filter, denied topics, PII masked
  or blocked.
- Customer-managed KMS key for secrets, logs, databases, cache, buckets and tables; Secrets Manager; IAM
  database authentication; CloudTrail; Bedrock invocation logging; GuardDuty; VPC flow logs.
- A red team of 31 attacks plus a global approval check, run before every production release.
</details>

<details markdown="1">
<summary><b>Cost engineering</b>: cost per request, per tenant, per model</summary>

- One `llm_cost` log line per model call: tenant, model, tokens, model cost, **guardrail cost**, latency.
- Per-tenant and per-model cost dashboard; a daily alarm before a tenant runs through its monthly budget.
- A benchmark and cost model that price any model at any volume, including the self-hosted break-even.
</details>

<details markdown="1">
<summary><b>Reliability and operations</b>: traces, alarms, evals, load tests, safe releases</summary>

- OpenTelemetry traces through API → agent → gateway → model → tools in AWS X-Ray, one `trace_id` per turn.
- An ops dashboard and 18 alarms, each naming the runbook that handles it.
- k6 load tests (smoke, load, stress, spike) run inside the VPC; autoscaling per service.
- Blue/green releases in prod with automatic rollback on alarms.
</details>

## Components and services provided

| Layer | Component | AWS services |
|---|---|---|
| Edge | Login, API, firewall | Cognito, API Gateway (HTTP API, JWT), WAF, internal ALBs |
| Serving | Streaming chat API | ECS Fargate, Bedrock |
| Serving | LLM gateway (multi-tenant) | ECS Fargate, RDS, ElastiCache, Bedrock, Guardrails |
| Serving | Self-hosted inference (optional) | ECS on EC2 GPU (g6), S3 model weights |
| Agents | Support agent | ECS Fargate (ARM64) or Bedrock AgentCore Runtime |
| Agents | Tools (Lambda, or MCP via AgentCore Gateway) | Lambda, DynamoDB |
| Knowledge | RAG ingestion and vector store | S3, Lambda, Titan embeddings, RDS pgvector |
| Data | Keys, budgets, spend, checkpoints, counters | RDS Postgres, ElastiCache Redis |
| Network | Private VPC with no NAT | VPC, endpoints, flow logs |
| Security | Encryption, audit, threat detection | KMS, Secrets Manager, CloudTrail, GuardDuty, Bedrock logs |
| Operations | Traces, dashboards, alarms | ADOT, X-Ray, CloudWatch, SNS |
| Cost | Cost per tenant and model | CloudWatch metric filters, dashboard, alarms |
| Quality | Evals, red team, benchmark, load tests | GitHub Actions, ECS (k6) |
| Delivery | CI/CD with an eval gate | GitHub Actions, OIDC roles, ECR, S3 state |

## Additional benefits

- **No long-lived credentials anywhere.** CI reaches AWS through short-lived OIDC sessions, services use IAM roles
  and IAM database tokens, and the remaining secrets live in Secrets Manager.
- **Vendor flexibility.** Callers use an OpenAI-compatible API and aliases, so moving between Bedrock models or
  to a self-hosted model is a configuration change.
- **One codebase for every environment.** Dev and prod are the same Terraform module with different sizes and
  switches, so what passed in dev is what runs in prod.
- **Build once, promote the same image.** Prod runs the exact image digests that passed the gate in dev.
- **Every decision is written down.** 11 architecture decision records explain the choices and the options
  rejected, so a new team can take it over.
- **Operations-ready on day one.** Alarms link to runbooks; dashboards, traces and a troubleshooting guide are
  part of the build.
- **Cost-aware by design.** Dev runs at ≈ $0.40/hour and is destroyed between sessions; the GPU tier sleeps
  outside working hours.
- **Client-ready documents.** Each document doubles as a consulting deliverable template
  ([deliverables guide](docs/deliverables.md)).

## Cost-benefit analysis

### What it costs

| Item | Cost | Notes |
|---|---|---|
| Dev platform, no GPU | **≈ $0.40/hour** (≈ $300/month if left on) | VPC endpoints, 3 ALBs, small Fargate tasks, db.t4g.micro, cache.t4g.micro, WAF |
| GPU tier (opt-in) | + ≈ $200/month | g6.xlarge on weekdays 08:45-20:00 only; needs a G-instance vCPU quota |
| Prod platform | ≈ $700-900/month before traffic | 2+ tasks per service, 3 AZs, Multi-AZ database, Redis replica |
| Traffic | **≈ $0.81 per 1,000 requests** | Gemma 3 4B with two guardrail checks |

| Requests per month | Gemma 3 4B | Gemma 3 27B |
|---|---|---|
| 10,000 | $8.07 | $8.38 |
| 100,000 | $80.75 | $83.82 |
| 1,000,000 | $807.50 | $838.22 |

Plus the shared platform (≈ $220/month on a 250-active-hour dev schedule). Prices: us-east-1 list prices of
2026-12-03.

### What the numbers show

- **The guardrail, not the model, drives the cost of short requests** (~99%). The biggest saving is a guardrail
  policy per route or tenant, not a smaller model.
- **Model size barely matters here:** the 27B model costs 4% more than the 4B one, at the same measured quality.
- **Self-hosting pays off for data residency, not cost:** a GPU's ≈ $260/month floor buys about 35 million
  requests' worth of Bedrock tokens at these request sizes.

### What you get for it

| Benefit | How it pays back |
|---|---|
| Visibility of every dollar | Per-request, per-tenant and per-model cost, so AI spend can be charged back and capped |
| Spend you can cap | Hard monthly budgets and rate limits per tenant and key; alarms before a budget runs out |
| Lower spend | Response cache, routing by task, output caps, scheduled GPUs, destroyable dev ([cost levers](docs/cost-report.md#4-cost-levers)) |
| Fewer failed releases | The eval and red-team gate stops regressions before production, and blue/green rolls back automatically |
| Lower risk | Private network, guardrails, least-privilege tools, approvals, audit logs |
| Faster delivery | Infrastructure, pipeline, tests and documents already built and measured; adapt instead of starting from zero |

Full model, method and assumptions: [cost report](docs/cost-report.md).

## Using it as a framework for new projects

The platform is built to be forked and adapted. Most changes are configuration in one file:

| To... | Change |
|---|---|
| Use other models or add an alias | `gateway/config.yaml` (aliases, fallbacks, retries) |
| Onboard a team or application | `gateway/tenants/tenants.yaml`, then `make gateway-tenants ENV=<env>` |
| Use your own documents | Put them in `data/kb/` and run `make kb-upload ENV=<env>` |
| Connect real business systems | Replace the tools in `services/mock-tools` and their roles in `infra/modules/mock-tools` |
| Change the agent's behaviour | Prompts and graph in `services/agent/app/graph.py` |
| Tune safety | Guardrail policy in `infra/modules/guardrail`; attacks in `evals/redteam/cases.yaml` |
| Define "good enough" | Questions in `evals/agent/dataset.yaml`, thresholds in `evals/baseline.json` |
| Turn components on or off | `enable_gpu_inference`, `enable_agent`, `enable_agentcore`, `enable_tracing` in `infra/envs/<env>/` |
| Size an environment | Service, database, Redis and GPU sizes in `infra/envs/<env>/main.tf` |
| Add an environment (e.g. staging) | Copy `infra/envs/dev` to `infra/envs/staging`, adjust sizes, run `make ci-bootstrap` with it |
| Reuse a single building block | Any of the 16 modules in `infra/modules/` works on its own (network, ECS service, RAG, edge, ...) |
| Bring an existing AI application | Point it at the gateway endpoint; deploy its container with `infra/modules/ecs-service` (as the agent and gateway are) or replace the agent image in `services/agent` |
| Release your own application through the pipeline | Add its image to `scripts/ci/build_images.sh`, its service to `infra/platform`, and its eval cases to `evals/` |
| Produce client documents | Follow the [deliverables guide](docs/deliverables.md) |

**Typical path for a new project:** fork → set the region and models → replace the knowledge base and tools →
write 20-50 eval questions for your domain → deploy dev → run evals and the red team → set the baseline → enable
the pipeline → promote to prod.

## CI/CD pipelines

```mermaid
flowchart LR
    PR["Pull request"] --> CI["ci.yml<br/>tests · lint · docs build<br/>terraform checks · Trivy · gitleaks"]
    PR --> PLAN["infra.yml<br/>terraform plan as PR comment"]
    MAIN["Merge to master"] --> B["Build images once<br/>(tag = git SHA)"]
    B --> DEV["Deploy dev"] --> GATE{"Eval + red-team<br/>gate"}
    GATE -- pass --> APPROVE["Reviewer approves"] --> PROD["Prod: blue/green<br/>alarm rollback"]
    GATE -- fail --> STOP["Stop: no prod"]
    NIGHT["Nightly"] --> N["drift check · full evals<br/>red team · cost report"]
    DOCS["Docs change"] --> PAGES["docs.yml<br/>site to GitHub Pages"]
```

| Workflow | Trigger | What it does |
|---|---|---|
| `ci.yml` | every pull request and push to master | 184 unit tests, ruff, strict docs build, Terraform fmt/validate/tflint, Trivy (IaC + images), gitleaks |
| `infra.yml` | pull requests touching infrastructure or gateway config | Terraform plan for dev and prod with read-only roles, posted as a PR comment |
| `deploy.yml` | merge to master, or manual | Build once → deploy dev → eval and red-team gate → approval → prod blue/green |
| `nightly.yml` | 02:07 IST, or manual | Drift detection (opens an issue), full evals with an LLM judge, red team, cost report |
| `docs.yml` | docs changes on master | Builds this documentation site and publishes it to GitHub Pages |

No AWS keys are stored in GitHub. Setup and details: [CI/CD](docs/cicd.md).

## Monitoring and early warning

The platform watches itself at four levels and alerts **before** users notice: service health, AI behaviour,
cost and security. Each alert says what is wrong and links to the runbook that fixes it.

```mermaid
flowchart LR
    SRC["Services, models, tools,<br/>database, edge, costs"] --> CW["CloudWatch metrics + logs<br/>X-Ray traces"]
    CW --> AL["18 alarms<br/>per environment"]
    AL --> SNS["Alert topic"]
    SNS --> EM["E-mail"]
    SNS -.-> CHAT["Slack / Teams<br/>(optional)"]
    SNS -.-> PAGE["Pager<br/>(optional, prod)"]
    AL --> RB["Runbook link<br/>in every alert"]
    AL --> RBK["Prod release<br/>auto-rollback"]
    CW --> DB["Ops, cost and<br/>trace dashboards"]
```

**What raises an alert:**

| Area | Alarm fires when | Why it's an early warning |
|---|---|---|
| Availability | A service has no healthy instance for 3 minutes; more than 5 server errors in 5 minutes at a service or at the API entry point | Outages are caught within minutes, often before the first complaint |
| Speed | p95 response time above its target for 15 minutes (chat 15 s, gateway 10 s, agent 30 s); model calls above 8 s | Slowness is flagged while it is still a trend, not an incident |
| Capacity | A service runs at its maximum number of instances for 15 minutes | Time to raise limits or quotas before requests start failing |
| AI model calls | More than 5 failed model calls in 5 minutes | Provider throttling or quota problems show up immediately |
| Misuse | More than 10 conversations blocked by the guardrail in 15 minutes | A possible attack or a misbehaving client, flagged as it happens |
| Agent tools | Tool or ingestion errors in two 5-minute periods in a row | Broken integrations are found before they break answers |
| Database | CPU above 80% for 15 minutes; under 2 GB free storage | Room to act before the database becomes the bottleneck |
| Cost | A tenant's daily spend passes 1/30 of its monthly budget | Overspend is visible on day one, not on the invoice |

**Where to look:**

| View | Shows |
|---|---|
| Operations dashboard | Requests, errors, response times and healthy instances per service; model calls and latency by route; guardrail blocks; tool errors; database health; the slowest agent conversations with a link to their trace |
| Cost dashboard | Requests, tokens, model and guardrail cost, cache hits and errors per tenant and per model |
| Traces (AWS X-Ray) | One request end to end: entry point → agent → each model call → each tool, with timings |

**Beyond the alarms:**

- **Release safety:** in production, a release that raises errors or loses healthy instances switches back to
  the previous version automatically.
- **Quality over time:** a nightly run repeats the full eval set (with an AI judge) and the red team, so answer
  quality and safety are tracked daily, not only at release.
- **Configuration drift:** the nightly check opens an issue when anyone changes the infrastructure outside the
  pipeline.
- **Security monitoring:** GuardDuty threat detection, CloudTrail audit logs, AI invocation logs and network flow
  logs.

Thresholds, severities and response times: [SLOs](docs/slos.md) and the [runbooks](docs/runbooks/README.md).

## Documentation set

| Document | For | What it covers |
|---|---|---|
| [Architecture](docs/architecture.md) | Architects, engineers | Context, components, network, request flows, data stores, environments, failure handling |
| [Architecture explorer](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/architecture-explorer.html) | Everyone | Clickable, animated version of the architecture with code and decisions |
| [Security](docs/security.md) | Security, risk, compliance | Threat model, trust boundaries, OWASP LLM Top 10 mapping, controls, red-team evidence, residual risks |
| [Cost report](docs/cost-report.md) | Budget owners, leadership | Unit economics, benchmark, monthly cost by volume, break-even, cost levers |
| [Evals](docs/evals.md) | ML engineers, product | Eval method, dataset, red team, release gate, how to add a case |
| [SLOs](docs/slos.md) | Operations | Service levels, error budget, alarms, dashboards, load-test capacity |
| [CI/CD](docs/cicd.md) | DevOps | Pipelines, eval gate, blue/green, one-time setup |
| [Decision records](docs/adr/README.md) | Architects | 11 ADRs: what was decided, why, and what was rejected |
| [Runbooks](docs/runbooks/README.md) | On-call | Incident flow, alarm-to-runbook map, 12 runbooks for real failures |
| [Deliverables guide](docs/deliverables.md) | Consultants, clients | How each document becomes a client deliverable; engagement packages |

Browse them all on the [documentation site](https://rishirajbansal.github.io/ai-llm-agents-deployment-platform/),
or locally with `make docs-serve`.

## Quick start

> [!IMPORTANT]
> Prerequisites: an AWS account with **Bedrock model access** for Gemma 3, Nova 2 Lite and Titan Text
> Embeddings v2; Terraform 1.16.x (the version CI uses; ≥ 1.10 works); AWS CLI v2; Docker with buildx;
> Python 3.12+; `make` (on Windows: Git Bash or WSL).

```bash
# 1. Tools and tests (no AWS needed)
python3 -m venv .venv && source .venv/bin/activate
make install && make test && make lint

# 2. One-time per AWS account: Terraform state bucket + GitHub OIDC roles (docs/cicd.md)
make ci-bootstrap GITHUB_REPO=<owner>/ai-llm-agents-deployment-platform

# 3. Configure and deploy dev (about 40 minutes for every phase)
cp infra/envs/dev/terraform.tfvars.example infra/envs/dev/terraform.tfvars   # region, model_id, options
make init ENV=dev                        # first time: commit the .terraform.lock.hcl it creates
make deploy ENV=dev                      # or one phase at a time: make deploy-phase-1 ... deploy-phase-7
make cognito-user ENV=dev EMAIL=you@example.com GROUP=approvers

# 4. Check it
make verify-phase7 ENV=dev               # traces, dashboards, alarms
make evals ENV=dev                       # 52 questions through API Gateway (~$0.30)

# 5. Tear down when you're done (VPC endpoints and RDS bill by the hour)
make destroy ENV=dev
```

`make help` lists every target by section. Step by step: [deploy runbook](docs/runbooks/deploy.md).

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
├── loadtests/k6/         load profiles: smoke, load, stress, spike
├── scripts/              verify_phaseN, run_evals, run_redteam, run_loadtest, cost_report, ci/
├── docs/                 architecture (+ interactive explorer) · security · cost · evals · SLOs · CI/CD · ADRs · runbooks
├── mkdocs.yml            documentation site (make docs-serve)
├── .github/              ci.yml · infra.yml · deploy.yml · nightly.yml · docs.yml
└── Makefile              every task, local or in CI
```

## Build history

The platform was built in eight phases, each with its own `make deploy-phase-N` / `verify-phaseN` and decision
records:

| Phase | Delivered | Decision records |
|---|---|---|
| 1. LLM serving basics | Private VPC with endpoints only, streaming FastAPI on Fargate, Bedrock | [0001](docs/adr/0001-no-nat-vpc-endpoints.md), [0002](docs/adr/0002-internal-alb-sse-streaming.md) |
| 2. Model gateway | LiteLLM aliases + fallbacks, tenants, budgets, cache, shared limits | [0003](docs/adr/0003-litellm-gateway-aliases.md), [0004](docs/adr/0004-tenant-keys-postgres-redis.md) |
| 3. Self-hosted inference | vLLM on ECS/EC2 GPU, weights from S3, schedule | [0005](docs/adr/0005-self-hosted-vllm-on-ecs-ec2.md) |
| 4. RAG and the agent | Ingestion, pgvector, tools, LangGraph agent, approvals, AgentCore with MCP tools | [0006](docs/adr/0006-agent-hosting-fargate-vs-agentcore.md) |
| 5. Security | Cognito, API Gateway, WAF, guardrail, KMS, audit, red team | [0007](docs/adr/0007-security-layers.md) |
| 6. Cost engineering | Per-request cost lines, tenant dashboard, model benchmark | [0008](docs/adr/0008-cost-engineering.md) |
| 7. Observability and reliability | Traces, alarms + runbooks, eval suite, load tests | [0009](docs/adr/0009-observability-evals-reliability.md) |
| 8. Package and publish | One platform module for dev + prod, CI/CD with eval gate and blue/green, documentation site and architecture explorer | [0010](docs/adr/0010-one-platform-module-per-environment.md), [0011](docs/adr/0011-cicd-eval-gate-blue-green.md) |

## Status and scope

| Area | Status |
|---|---|
| Phases 1-7 in dev | Deployed, verified and measured (results above) |
| Prod environment, CI/CD, blue/green | Built and statically validated; the first production run through the pipeline is next |
| Data | Synthetic only (`data/kb`, `services/mock-tools`) |

This is a reference implementation. Review every control against your own requirements before running regulated
workloads; known gaps are listed as residual risks in the [security document](docs/security.md).

## Work with me

I design and build platforms like this one: private LLM gateways, RAG, AI agents with safe tool use, evals and
release gates, cost engineering and production operations on AWS.

- **AI platform review:** architecture, security, cost and quality assessment of an existing setup
- **Production readiness:** evals, SLOs, alarms, runbooks and an eval-gated release process
- **Build:** this platform, adapted to your models, data, tools and compliance needs

Reach me on [LinkedIn](https://www.linkedin.com/in/rishirajbansal) or at rishi@rishirajbansal.com.

## License

Licensed under the [Apache License 2.0](LICENSE): you may use, modify and distribute this project, including
commercially, provided you keep the copyright and [NOTICE](NOTICE) and state any changes you make.

AI models are not part of this repository and keep their own terms: Gemma (Google's Gemma terms) and Nova (AWS
service terms) are accepted through Amazon Bedrock model access; Qwen3 (Apache-2.0) is downloaded from Hugging
Face by the GPU tier. Third-party software and container images used at build or run time keep their own licenses.

Copyright 2026 Rishi Raj Bansal.
