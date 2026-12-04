# ADR 0006: Hosting the support agent: ECS Fargate vs Amazon Bedrock AgentCore Runtime

- Status: Accepted (both paths built; AgentCore is the default for new agents, Fargate stays supported)
- Amended: 2026-12-04 by [ADR 0010](0010-one-platform-module-per-environment.md): prod runs the Fargate path (behind API Gateway + Cognito, traced, blue/green releases); AgentCore stays available per environment (`enable_agentcore`)
- Date: 2026-12-02

## Context
Phase 4 adds a LangGraph support agent with four tools (search_docs, get_customer, get_orders, draft_ticket) and a
human approval step before a ticket is created. We built and deployed the same agent two ways to compare them:

| | Fargate path | AgentCore path |
|---|---|---|
| Compute | ECS service, 1+ ARM64 tasks (0.5 vCPU, 1 GB), always on | AgentCore Runtime, one microVM per session, VPC mode |
| Entry point | Internal ALB, `POST /invocations` | `InvokeAgentRuntime` (IAM / SigV4), same `/invocations` contract |
| Tools | `lambda:InvokeFunction` on the mock-tools Lambda (`lambda` VPC endpoint) | AgentCore Gateway (MCP, `AWS_IAM` authorizer) -> same Lambda (`bedrock-agentcore.gateway` endpoint) |
| LLM | LiteLLM gateway, alias `agent`, tenant `support` | same |
| State | LangGraph `PostgresSaver` in RDS (db `agent`) | same database |
| Image | `services/agent`, linux/arm64 | the same image and tag |

The code is identical: `TOOL_BACKEND=lambda|gateway` is the only behavioural switch. That keeps the comparison
about hosting, not about two codebases.

## Comparison

### Cost (us-east-1 list prices, December 2026; check the pricing pages before relying on them)
| Item | Fargate | AgentCore |
|---|---|---|
| Compute rate | ARM $0.03238 / vCPU-h, $0.00356 / GB-h, billed while the task runs | ARM $0.1276 / vCPU-h, $0.0169 / GB-h, billed per second while a session is active; CPU is not billed during I/O wait |
| Idle cost | 0.5 vCPU / 1 GB x 730 h = **~$14.40/month** per task, plus internal ALB **~$22/month** | **$0** compute when no session is active |
| Per agent turn (~10 s, mostly waiting on the LLM, ~1 vCPU-s of CPU, 1 GB held ~130 s incl. idle reclaim) | marginal ~$0 until a task is saturated | **~$0.0007** (memory dominates) |
| Tool calls | Lambda only | + Gateway **$0.005 per 1,000** calls (ListTools, InvokeTool) |
| Private connectivity | `lambda` endpoint x 2 AZ: ~$14.60/month | `bedrock-agentcore.gateway` endpoint x 2 AZ: ~$14.60/month |

Break-even, ignoring the shared pieces (LLM tokens, RDS, the endpoint each path needs): the Fargate path's fixed
~$36/month buys roughly **50,000 agent turns/month** on AgentCore. Below that AgentCore is cheaper; well above it,
always-on tasks win, and Fargate Spot or a Savings Plan widen the gap. LLM tokens (via LiteLLM) cost the same on
both and dominate at any real volume, so the hosting choice is rarely the big cost lever.

### Control
- **Fargate**: we own everything around the container: ALB (timeouts, auth in front, WAF), autoscaling policy,
  sidecars (e.g. an OTel collector), ECS Exec for live debugging, any request duration, SSE/WebSocket streaming
  behind our ALB, x86 or ARM.
- **AgentCore**: one isolated microVM per session (memory and filesystem never shared between users: strong for
  multi-tenant agents that run tools), managed scaling with no capacity planning, session lifetime up to 8 h,
  built-in observability. Limits we accept: ARM64 only, fixed `/invocations` + `/ping` contract on port 8080, no
  shell into a running session, VPC ENIs only in supported AZs (us-east-1: use1-az1/az2/az4), cold starts on new
  sessions, IAM (SigV4) or JWT as the only inbound auth.
- **Gateway vs direct Lambda**: the Gateway gives one MCP endpoint with IAM auth, tool listing and (optionally)
  semantic tool search for any MCP client; direct invoke is simpler and has one less hop, but every new tool means
  new IAM and client code in each agent.

### Effort
- **Fargate**: reused the Phase 1 `ecs-service` module (one module call + two egress rules). Operating it is the
  ECS we already run: deployments, alarms, capacity, patching the base image.
- **AgentCore**: new module (runtime, gateway, 4 targets, 2 roles, SG; ~300 lines of HCL). The Terraform resources
  are recent; we hit details that cost time: runtime names can't contain hyphens, target names can't contain
  underscores (so tool names arrive as `get-customer___get_customer`), the AZ restriction for VPC mode, and SigV4
  signing of MCP requests (no API key option with `AWS_IAM`). Two more surfaced only at runtime:
  - in VPC mode the runtime pulls its image through its own ENIs, so its security group needs HTTPS egress to the
    S3 prefix list (ECR layers live in S3); without it the runtime shows READY and every call fails with a 502
    after ~60 s;
  - the Gateway accepts only the MCP versions in its `supportedVersions` (default 2025-03-26) and answers others
    with HTTP 400 (-32022), so the client must keep the version negotiated in `initialize`.
  Day-2 effort is lower: no tasks to size or scale. Debugging is harder (no shell into a session), which is why the
  agent has a `{"action": "diagnostics"}` invocation that checks every dependency with short timeouts.
- **Shared**: the durable checkpointer was required by both: the approval resume can land on another task
  (Fargate) or another microVM (AgentCore), so in-memory state would break the human-in-the-loop flow on either.

### Lock-in
- **Code**: low on both. The container is a plain FastAPI app; the AgentCore contract is just HTTP routes, and the
  same image runs on Fargate today. The graph uses LiteLLM's OpenAI API, not a Bedrock SDK.
- **Tools**: the Gateway speaks MCP, an open protocol, and the tools are an ordinary Lambda; moving off the Gateway
  means switching `TOOL_BACKEND`, not rewriting tools. The SigV4 auth on the MCP endpoint is AWS-specific.
- **Operations**: AgentCore-specific: the invoke API and session-ID semantics callers depend on, IAM conditions,
  log locations, and the Terraform resources. Fargate is AWS-specific too, but the same image would run on any
  container platform behind any load balancer.

## Decision
- Keep **one image, two hosts**. It costs a few environment variables and keeps the exit door open.
- **AgentCore Runtime is the default** for new, interactive agents: they are bursty, per-user and often idle, where
  scale-to-zero and per-session isolation matter more than the higher per-second rate.
- **Fargate stays** for agents with steady traffic above ~50k turns/month, long-running streams, or needs AgentCore
  doesn't meet (x86-only dependencies, sidecars, custom ALB auth, AZs outside AgentCore's list).
- **Tools go behind AgentCore Gateway** whenever more than one agent or client uses them; single-agent tools can
  stay on direct invoke.
- **Durable checkpoints are mandatory** for any agent with human approval, on either host.

## Consequences
- Two deployment targets to keep healthy: `scripts/verify_phase4.sh` runs the same behaviour test against both.
- Callers of the AgentCore path need IAM credentials (`bedrock-agentcore:InvokeAgentRuntime`); a web front end will
  need a JWT authorizer (Cognito or our IdP) on the runtime instead.
- Shortcut to fix before production: the agent, ingestion and AgentCore all use the RDS master user. Create
  `rag_reader`, `rag_writer` and `agent_checkpoints` roles with only the grants each needs.
- Re-check the break-even after the first month of real traffic (CloudWatch: AgentCore vCPU-hours and GB-hours
  vs Fargate task-hours).

## Alternatives considered
- **Bedrock Agents (managed orchestration)**: less code, but the orchestration loop and the approval step would be
  Bedrock's, not our LangGraph graph; harder to test locally and to move.
- **Lambda for the agent**: cheapest idle cost, but a paused approval plus multi-step turns hit the 15-minute limit
  and cold-start every turn; AgentCore is the managed version of this idea with sessions.
- **EKS**: a second orchestrator for one service; not justified (same reasoning as ADR 0005).
