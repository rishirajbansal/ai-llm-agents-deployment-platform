# Architecture Decision Records

One decision per file: the context that forced it, what was chosen, the alternatives, and what it costs. Records
are never rewritten after acceptance; a later record amends or supersedes them, and both say so.

| # | Decision | Status | Phase | In one line |
|---|---|---|---|---|
| [0001](0001-no-nat-vpc-endpoints.md) | No NAT: VPC endpoints only | Accepted | 1 | Prompts and answers never leave the AWS network; no internet path to exfiltrate through |
| [0002](0002-internal-alb-sse-streaming.md) | SSE streaming behind an internal ALB | Accepted | 1 | Idle timeouts aligned (300 s) so long streams survive |
| [0003](0003-litellm-gateway-aliases.md) | LiteLLM gateway with model aliases | Accepted | 2 | Callers name `fast`/`smart`, never a model ID; fallbacks in one place |
| [0004](0004-tenant-keys-postgres-redis.md) | Tenant keys in Postgres, counters in Redis | Accepted | 2 | Budgets and limits per tenant, shared across gateway tasks |
| [0005](0005-self-hosted-vllm-on-ecs-ec2.md) | Self-hosted vLLM on ECS/EC2 GPU | Accepted | 3 | Same ECS tooling, weights from S3, scale to zero by schedule |
| [0006](0006-agent-hosting-fargate-vs-agentcore.md) | Agent hosting: Fargate vs AgentCore | Accepted, amended by 0010 | 4 | Same image on both; AgentCore cheaper below ~50k turns/month |
| [0007](0007-security-layers.md) | Security layers | Accepted | 5 | Cognito + JWT twice, guardrail in the gateway, one role per tool, KMS, audit |
| [0008](0008-cost-engineering.md) | Cost engineering | Accepted | 6 | One cost line per call, per-tenant dashboard, priced benchmark |
| [0009](0009-observability-evals-reliability.md) | Observability, evals, reliability | Accepted | 7 | OTel → X-Ray, alarms tied to runbooks, evals and load tests as checks |
| [0010](0010-one-platform-module-per-environment.md) | One platform module per environment | Accepted | 8 | dev and prod run the same Terraform with different sizes and protections |
| [0011](0011-cicd-eval-gate-blue-green.md) | CI/CD with an eval gate and blue/green | Accepted | 8 | OIDC, plans on PRs, eval + red-team gate, build-once promotion, alarm rollback |

```mermaid
flowchart LR
    A1["0001 VPC endpoints"] --> A3["0003 gateway"] --> A4["0004 tenants"]
    A3 --> A5["0005 vLLM"]
    A3 --> A6["0006 agent hosting"] --> A7["0007 security"]
    A4 --> A8["0008 cost"]
    A7 --> A9["0009 observability + evals"] --> A11["0011 CI/CD gate"]
    A10["0010 platform module"] --> A11
    A10 -. amends .-> A6
```

## Writing a new record

Copy [template.md](template.md), take the next number, set the status to **Proposed**, and open a PR. It becomes
**Accepted** when merged. To change a past decision, write a new record and mark the old one
"Superseded by NNNN" (or "Amended by NNNN" for a partial change).
