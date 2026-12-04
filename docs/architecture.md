# Architecture

| | |
|---|---|
| **Purpose** | How the platform is built, how a request flows through it, and why it is built this way |
| **Audience** | Architects, CTOs, engineers joining the project, reviewers |
| **Scope** | Phases 1-8: serving, gateway, self-hosted inference, RAG + agent, security, cost, observability, delivery |
| **Source of truth** | `infra/platform` (Terraform), `gateway/config.yaml`, `services/*` |

> [!NOTE]
> **Summary.** All workloads run in private subnets with no internet route. Users reach the agent and the chat
> API through API Gateway (Cognito JWT) and WAF; applications reach models through one LiteLLM gateway that
> applies tenant budgets, caching, fallbacks and a Bedrock Guardrail on every call. The agent's tools are separate
> Lambdas with one IAM role each, and creating a ticket waits for a human approver. Everything is defined in one
> Terraform module deployed as `dev` and `prod`.

> [!TIP]
> **Interactive version.** [Open the architecture explorer](architecture-explorer.html): click any component for its
> code and the matching ADR, or play a request (agent turn, chat, tenant call, ingestion, release) through the system.

## Contents

1. [Context](#1-context) · 2. [Components](#2-components) · 3. [Network](#3-network) ·
4. [Request flows](#4-request-flows) · 5. [Data](#5-data) · 6. [Environments](#environments) ·
7. [Scaling and failure handling](#7-scaling-and-failure-handling) · 8. [Technology choices](#8-technology-choices)

## 1. Context

Who uses the platform and what it depends on.

```mermaid
flowchart TB
    staff["Support staff<br/>agents and approvers"]
    apps["Internal applications<br/>(tenants: Acme, Globex, ...)"]
    ops["Platform team<br/>on call, CI/CD"]

    subgraph platform["LLM agents platform (one AWS account per environment, or shared)"]
        direction LR
        edge["Edge<br/>Cognito, API Gateway, WAF"]
        core["Agent, chat API,<br/>LLM gateway"]
        data["Knowledge base, tools,<br/>tenant keys, checkpoints"]
    end

    bedrock["Amazon Bedrock<br/>Gemma 3, Nova 2 Lite,<br/>Titan embeddings, Guardrails"]
    gh["GitHub Actions<br/>(OIDC, no stored keys)"]

    staff -- "HTTPS, JWT" --> edge
    apps -- "OpenAI API, virtual key<br/>(inside the VPC)" --> core
    edge --> core --> data
    core -- "VPC endpoint" --> bedrock
    gh -- "deploy, eval gate" --> platform
    ops -- "dashboards, alarms, runbooks" --> platform
```

| Actor | Enters through | Can do |
|---|---|---|
| Support agent (Cognito group `agents`) | API Gateway `POST /agent/invocations` with an ID token | Ask questions, look up customers/orders/tickets, draft tickets |
| Approver (group `approvers`) | Same | All of the above, plus approve or reject ticket drafts |
| Internal application (tenant) | LiteLLM gateway ALB inside the VPC, virtual key | Call the model aliases its team allows, within its budget and rate limits |
| CI/CD | GitHub OIDC → IAM role per environment | Plan (read-only) on PRs; deploy only from the matching GitHub environment |

## 2. Components

```mermaid
flowchart LR
    subgraph edge["Edge"]
        COG["Cognito<br/>user pool, MFA"]
        APIGW["API Gateway HTTP API<br/>JWT authorizer, throttling"]
        WAF["WAF<br/>rate limit, managed rules"]
    end

    subgraph compute["Compute (private subnets)"]
        AGENT["Support agent<br/>LangGraph · Fargate ARM64"]
        API["Chat API<br/>FastAPI SSE · Fargate"]
        GW["LLM gateway<br/>LiteLLM · Fargate"]
        GPU["vLLM Qwen3 8B<br/>ECS on EC2 g6/g5 (optional)"]
        ACR["AgentCore Runtime<br/>same agent image (optional)"]
    end

    subgraph tools["Tools and ingestion (Lambda)"]
        T1["search_docs"]
        T2["get_customer · get_orders<br/>get_tickets"]
        T3["create_ticket"]
        ING["ingestion + DB bootstrap"]
    end

    subgraph data["Data"]
        PG[("RDS Postgres<br/>litellm · rag (pgvector) · agent")]
        RD[("ElastiCache Redis<br/>cache, shared limits")]
        DDB[("DynamoDB<br/>customers, orders, tickets")]
        S3D[("S3 docs bucket")]
    end

    BR["Amazon Bedrock<br/>models · embeddings · guardrail"]

    COG -.-> APIGW
    APIGW --> WAF --> AGENT & API
    AGENT -- "agent alias" --> GW
    AGENT --> T1 & T2 & T3
    AGENT --> PG
    GW --> BR & GPU
    GW --> PG & RD
    API --> BR
    T1 --> PG
    T2 & T3 --> DDB
    S3D -- "S3 event" --> ING --> PG
    ING -- "embeddings" --> BR
    ACR -. "MCP via AgentCore Gateway" .-> T1 & T2 & T3
```

| Component | Runs on | Responsibility | Code / Terraform |
|---|---|---|---|
| Chat API | ECS Fargate (x86) behind an internal ALB | Streaming chat (SSE) straight to Bedrock, token cap per request | `services/api`, `module.llm_service` |
| LLM gateway | ECS Fargate behind an internal ALB | Model aliases, fallbacks, tenant keys + budgets, cache, guardrail, per-request cost lines, traces | `gateway/`, `module.gateway` |
| Support agent | ECS Fargate (ARM64) behind an internal ALB | LangGraph graph: plan → tools → answer; approval interrupt; token verified again | `services/agent`, `module.agent` |
| Agent on AgentCore | Bedrock AgentCore Runtime (optional) | Same image, tools through AgentCore Gateway (MCP) | `module.agentcore`, [ADR 0006](adr/0006-agent-hosting-fargate-vs-agentcore.md) |
| Tools | Lambda, one function and one IAM role per tool | Look-ups and ticket creation with argument validation | `services/mock-tools`, `module.mock_tools` |
| Ingestion | Lambda on S3 events | Chunk, embed (Titan v2), upsert into pgvector; DB bootstrap (roles, grants) | `services/ingestion`, `module.rag_ingestion` |
| Self-hosted model | ECS on EC2 GPU instances, scheduled | vLLM OpenAI server; weights synced from S3 | `module.gpu_inference`, [ADR 0005](adr/0005-self-hosted-vllm-on-ecs-ec2.md) |
| Edge | Cognito, API Gateway, WAF | Authentication, authorization (groups), throttling, web attack filtering | `module.cognito`, `module.api_edge`, `module.waf` |
| Security baseline | KMS, CloudTrail, GuardDuty, Bedrock invocation logs | Encryption, audit, threat detection | `module.security`, [ADR 0007](adr/0007-security-layers.md) |
| Observability | ADOT sidecars, X-Ray, CloudWatch | Traces, ops dashboard, 18 alarms, cost dashboard | `module.observability`, `module.cost_dashboard` |

### Model aliases

Callers name an alias, never a model ID. Changing a model is one edit in `gateway/config.yaml`.

| Alias | Primary | Fallback (after retries) | Used for |
|---|---|---|---|
| `fast` | Gemma 3 4B (Bedrock) | Nova 2 Lite | Short answers, classification, extraction |
| `smart` | Gemma 3 12B | Gemma 3 27B | Reasoning, longer answers |
| `agent` | Nova 2 Lite (us. inference profile) | `smart` | Tool calling for the support agent |
| `private` | Qwen3 8B on vLLM (own GPUs) | `fast` (outside GPU hours) | Data that must stay on own instances |

## 3. Network

No subnet has a route to the internet: there is no NAT gateway and no internet gateway on the workload path.
Every AWS API is reached through a VPC endpoint, so prompts, answers and documents stay on the AWS network
([ADR 0001](adr/0001-no-nat-vpc-endpoints.md)).

```mermaid
flowchart TB
    internet(("Internet"))
    subgraph aws["AWS region"]
        APIGW["API Gateway<br/>(regional, public HTTPS)"]
        subgraph vpc["VPC 10.20.0.0/16 (dev) · 10.30.0.0/16 (prod) - private subnets only"]
            VL["VPC link ENIs"]
            subgraph az["2 AZs (dev) · 3 AZs (prod)"]
                ALB1["ALB api"] --> API["API tasks"]
                ALB2["ALB agent"] --> AG["agent tasks"]
                ALB3["ALB gateway"] --> GW["gateway tasks"]
                LMB["search_docs + ingestion<br/>Lambda ENIs"]
                RDS[("RDS")]
                RED[("Redis")]
            end
            EP["Interface endpoints<br/>bedrock-runtime · ecr.api · ecr.dkr · logs · monitoring<br/>secretsmanager · ssmmessages · lambda · xray<br/>bedrock-agentcore.gateway · (ecs, ecs-agent, ecs-telemetry: GPU)"]
            S3EP["S3 gateway endpoint"]
        end
        SVC["Bedrock · ECR · CloudWatch · Secrets Manager<br/>Lambda · X-Ray · S3"]
    end

    internet --> APIGW --> VL --> ALB1 & ALB2
    AG --> ALB3
    API & AG & GW & LMB --> EP --> SVC
    API & AG & GW --> S3EP
    GW --> RDS & RED
    AG --> RDS
    LMB --> RDS
```

| Rule | Implemented as |
|---|---|
| Only API Gateway reaches the API and agent ALBs | ALB security groups allow the VPC link security group only |
| Only the VPC reaches the gateway ALB | Gateway ALB allows the VPC CIDR (+ `gateway_extra_client_cidrs` in prod for VPN/peering) |
| Tasks accept traffic only from their ALB | Task security group ingress = ALB security group |
| Egress is explicit | Task security groups allow the endpoints, S3 prefix list, and named data stores only |
| Endpoints accept only the platform | Endpoint security group ingress from the task / Lambda security groups |
| Evidence | VPC flow logs (14 days dev, 90 days prod), KMS-encrypted |

## 4. Request flows

### 4.1 Streaming chat (Chat API)

```mermaid
sequenceDiagram
    autonumber
    actor U as Caller
    participant E as API Gateway + WAF
    participant A as Chat API (FastAPI)
    participant B as Bedrock (Converse stream)
    U->>E: POST /v1/chat (ID token)
    E->>E: verify JWT (issuer, audience), throttle
    E->>A: VPC link → ALB → task
    A->>A: validate body, cap max_tokens (MAX_TOKENS_LIMIT)
    A->>B: ConverseStream via bedrock-runtime endpoint
    loop tokens
        B-->>A: delta
        A-->>U: SSE "delta" (internal callers) / buffered JSON (via API Gateway)
    end
    A->>A: log one JSON line: latency, time to first token, tokens, trace_id
```

API Gateway HTTP APIs buffer responses, so streaming (SSE) is available to callers inside the VPC; callers through
the edge get the complete answer ([ADR 0002](adr/0002-internal-alb-sse-streaming.md), [ADR 0007](adr/0007-security-layers.md)).

### 4.2 Knowledge base: ingestion and retrieval

```mermaid
sequenceDiagram
    autonumber
    participant O as Operator / CI
    participant S as S3 docs bucket
    participant I as Ingestion Lambda
    participant BR as Bedrock (Titan v2)
    participant PG as pgvector (rag db)
    participant T as search_docs Lambda
    O->>S: make kb-upload (sync data/kb)
    S-)I: ObjectCreated / ObjectRemoved event
    I->>I: extract text, chunk (size + overlap)
    I->>BR: embed chunks
    I->>PG: upsert chunks + vectors (rag_writer, IAM token)
    Note over T,PG: later, during an agent turn
    T->>BR: embed the question
    T->>PG: nearest chunks (rag_reader, IAM token)
    T-->>T: passages with source and score
```

### 4.3 Agent turn with a tool and human approval

```mermaid
sequenceDiagram
    autonumber
    actor S as Support agent
    actor P as Approver
    participant E as API Gateway + WAF
    participant AG as Agent (LangGraph)
    participant GW as LLM gateway
    participant GR as Guardrail
    participant M as Model (agent alias)
    participant L as Tool Lambdas
    participant CK as Checkpoints (Postgres)

    S->>E: POST /agent/invocations "C0001's router from O1002 arrived damaged, draft a ticket"
    E->>AG: ID token + prompt
    AG->>AG: verify token again (JWKS), thread = user sub
    AG->>GW: chat + tool schemas
    GW->>GR: check latest user message
    GW->>M: Converse with tools
    M-->>GW: call get_customer(C0001)
    GW->>GR: check answer
    GW-->>AG: tool call
    AG->>L: get_customer (own IAM role, validated args)
    L-->>AG: customer, plan
    AG->>GW: next step (tool result)
    GW-->>AG: call draft_ticket(priority=high, ...)
    AG->>CK: interrupt(): save state, status awaiting_approval
    AG-->>S: draft ticket, waiting for approval
    P->>E: POST /agent/invocations: resume (thread id, approve)
    E->>AG: approver token (group approvers)
    AG->>CK: resume from checkpoint
    AG->>L: create_ticket (approved_by from the token, idempotency key)
    L-->>AG: ticket T-...
    AG-->>P: ticket created
```

Every hop carries one trace: `agent.turn` → `litellm_request` (model, tokens) → `tool.call` → Lambda segment, all
in X-Ray under the `trace_id` the agent returns ([ADR 0009](adr/0009-observability-evals-reliability.md)).

## 5. Data

| Store | Holds | Who can read / write | Protection |
|---|---|---|---|
| RDS Postgres `litellm` | Tenant teams, virtual keys (hashed), budgets, spend logs | Gateway (master user, IAM token after first start) | KMS CMK, TLS required, private subnets; prod: Multi-AZ, 14-day backups, deletion protection |
| RDS Postgres `rag` | Document chunks + embeddings (pgvector) | `rag_writer` (ingestion), `rag_reader` (search_docs), IAM tokens | `PUBLIC` connect revoked |
| RDS Postgres `agent` | LangGraph checkpoints (conversation state, pending approvals) | `agent_app` (IAM token) | Same |
| ElastiCache Redis | Opt-in response cache (namespaced per tenant), shared rate-limit and spend counters | Gateway (AUTH token) | TLS, AUTH, KMS CMK at rest; prod: replica + failover |
| DynamoDB | Synthetic customers, orders, tickets | One role per tool; create_ticket can only insert | KMS CMK |
| S3 docs bucket | Knowledge-base source documents | Ingestion (read), operators (write) | KMS CMK, CloudTrail data events |
| S3 audit bucket | CloudTrail, Bedrock invocation logs (prompts and answers) | Security team | KMS CMK, versioned, lifecycle; prod: 1-year retention |
| Secrets Manager | LiteLLM master key, DB password, Redis token, vLLM key, tenant keys | The service that needs each one | KMS CMK; prod: 30-day recovery window |
| CloudWatch Logs | One JSON line per request / turn / model call (sizes, IDs, timings, cost; no prompt text) | Operators | KMS CMK; 30 days dev, 90 days prod |

## Environments

Both environments are the same Terraform module (`infra/platform`) with different inputs
([ADR 0010](adr/0010-one-platform-module-per-environment.md)).

| Setting | dev | prod |
|---|---|---|
| Availability zones | 2 | 3 |
| Tasks per service (min / max) | 1 / 3-4 | 2 / 6-10 |
| Task size (API, gateway, agent) | 0.5-1 vCPU | 1 vCPU, 2 GB |
| Postgres | db.t4g.micro, single AZ, 1-day backups | db.t4g.medium, Multi-AZ, 14-day backups, Performance Insights |
| Redis | 1 × cache.t4g.micro | 2 × cache.t4g.small, automatic failover |
| Releases | Rolling, circuit breaker + alarm rollback | Blue/green, 10-minute bake, alarm rollback |
| Protection | Everything destroyable | Deletion protection, final snapshot, 30-day recovery windows, no force-delete |
| ECS Exec (shell into tasks) | On | Off |
| Log retention | 14-30 days | 90 days; audit 1 year |
| AgentCore | On | Off (Fargate agent is the production path) |
| GPU tier | Optional, weekdays 08:45-20:00 | Optional, always on, 2 instances |

## 7. Scaling and failure handling

| Concern | Design |
|---|---|
| Load | Target tracking on CPU (60%) and on ALB requests per task: gateway 300/min, API 120/min, agent 60/min; scale out after 60 s |
| Model throttling | LiteLLM retries (2) then falls back to another model; per-tenant rpm/tpm limits protect shared quota |
| Model or provider outage | Fallback chain per alias; `private` falls back to `fast` when the GPU tier is off |
| Long agent turns | ALB idle timeout 300 s; API Gateway cuts at 30 s, but the turn is checkpointed and can be read back |
| Crash on deploy | ECS circuit breaker rolls back; prod blue/green rolls back on 5xx or no-healthy-target alarms |
| Duplicate side effects | `create_ticket` takes an idempotency key; approvals resume from checkpoints, not from the request |
| Database credentials | IAM tokens (15 minutes) for every app user; the gateway picks token or password at start (`gateway/db_auth.py`) |
| Lost task state | None kept in tasks: conversation state in Postgres, counters in Redis |

Measured limits and the load-test result are in [SLOs](slos.md#capacity-and-load-test).

## 8. Technology choices

| Need | Choice | Main alternative | Why ([ADR](adr/README.md)) |
|---|---|---|---|
| Network egress | VPC endpoints only | NAT gateway | Data stays on AWS; no internet path to exfiltrate through (0001) |
| Model access | LiteLLM gateway | Direct SDK calls per app | Aliases, fallbacks, tenant budgets and guardrail in one place (0003, 0004) |
| Self-hosted model | vLLM on ECS/EC2 | SageMaker, EKS | Same ECS tooling as the rest; scale to zero by schedule (0005) |
| Agent framework | LangGraph | Bedrock Agents | Durable interrupts for approval, portable between hosts (0006) |
| Agent host | Fargate (+ AgentCore option) | AgentCore only | Cost below ~50k turns/month, VPC tools, same image both ways (0006) |
| Content safety | Bedrock Guardrail in the gateway | Library in each app | Covers every caller and model, including vLLM (0007) |
| Vector store | pgvector on the existing RDS | OpenSearch Serverless, Bedrock KB | No new always-on service; SQL + vectors together |
| Telemetry | OpenTelemetry + X-Ray | Langfuse, Datadog | AWS-native, no data leaves the account (0009) |
| Delivery | Terraform + GitHub Actions + OIDC | CDK, CodePipeline | One module per environment, plans on PRs, eval gate (0010, 0011) |
