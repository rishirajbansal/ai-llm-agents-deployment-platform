# agent

LangGraph support agent. One ARM64 image, two hosts: ECS Fargate (`TOOL_BACKEND=lambda`) and Amazon Bedrock
AgentCore Runtime (`TOOL_BACKEND=gateway`). See [ADR 0006](../../docs/adr/0006-agent-hosting-fargate-vs-agentcore.md).

```
START -> agent (LLM via LiteLLM "agent" alias) --tool calls--> tools -> agent -> ... -> END
                                                      |
       search_docs   Titan v2 embedding + pgvector (doc_chunks, written by services/ingestion)
       get_customer  mock-tools Lambda (direct) or AgentCore Gateway (MCP)
       get_orders    "
       draft_ticket  interrupt() -> human approves / edits / rejects -> create_ticket (idempotency key)
```

## API (AgentCore Runtime contract; Fargate serves the same routes behind its internal ALB)
| Route | Body | Result |
|---|---|---|
| `GET /ping` | | `{"status": "Healthy"}` |
| `GET /ready` | | builds the graph (gateway key, databases, tool backend) or returns 503 with the reason |
| `POST /invocations` | `{"prompt": "...", "thread_id": "..."}` | `status: completed` with `answer`, or `status: awaiting_approval` with `approval.draft` |
| `POST /invocations` | `{"thread_id": "...", "resume": {"approved": true, "edits": {"priority": "high"}, "reviewer": "sam"}}` | continues the paused run; only `subject`, `body`, `priority` are editable |

`thread_id` defaults to the AgentCore session header, so on AgentCore one runtime session = one conversation.
A new prompt while an approval is pending, or a resume with nothing pending, returns 409.

## Configuration (environment)
| Variable | Meaning |
|---|---|
| `GATEWAY_URL`, `GATEWAY_API_KEY_SECRET` (or `GATEWAY_API_KEY`) | LiteLLM gateway and the `support` tenant key (`{"key": ...}` in Secrets Manager) |
| `AGENT_MODEL` | LiteLLM alias, default `agent` (Nova 2 Lite: reliable tool calling) |
| `TOOL_BACKEND` | `lambda` + `TOOLS_FUNCTION_NAME`, or `gateway` + `MCP_GATEWAY_URL` |
| `DATABASE_*` | RDS host/user; password from `DATABASE_PASSWORD` (ECS secret) or `DATABASE_PASSWORD_SECRET_ARN` |
| `RAG_DB_NAME`, `CHECKPOINT_DB_NAME`, `CHECKPOINTER` | `rag`, `agent`, `postgres` (use `memory` only locally: approvals then don't survive a restart) |

## Tests
`make agent-test`: scripted chat model, fake tools and retriever, in-memory checkpoints. Covers the approval gate
(nothing created before approval, edits limited, exactly one ticket per approval, rejection), the HTTP contract,
the Lambda backend and the MCP/SigV4 gateway client. `phase4_test.py` is the live test (Fargate via ECS Exec,
AgentCore via `--agentcore-arn`).
