# Runbook: agent errors and tool failures

**Alarms:** `llm-ops-<env>-agent-5xx`, `llm-ops-<env>-tool-errors` (and `agent-unhealthy` -> [service-down](service-down.md))
**Symptoms:** agent HTTP 500/409/503, answers like "the tool failed", approvals that never complete, evals failing
in the `tools`/`combined`/`approval` categories.

## 1. Which tool, which error? (3 minutes)
Lambda errors per function are on the ops dashboard ("Tools"). Then the function's log:
```bash
aws logs tail /aws/lambda/mock-tools-<env>-<tool-name> --since 30m     # get-customer, get-orders, search-docs, ...
```
In X-Ray, the agent's `tool.call` span (attribute `tool.name`) has the Lambda invocation as a child segment
(active tracing), with its duration and error.

| Error | Cause | Fix |
|---|---|---|
| `invalid arguments: ...` | the model sent arguments that fail validation | expected for bad input; if frequent for valid questions, check `services/agent/app/tool_rules.py` vs `services/mock-tools/mock_tools/validation.py` |
| `AccessDeniedException` | a tool role lost a permission (each tool has its own role) | `terraform apply` on `module.mock_tools` |
| search_docs: `PAM authentication failed for user "rag_reader"` / timeouts | IAM DB auth for `rag_reader`, or the DB security group rule | re-run the bootstrap (`aws lambda invoke --function-name rag-ingest-<env>-db-bootstrap out.json`), check `phase4_db_clients` |
| search_docs returns no passages | knowledge base not ingested | `make kb-upload`, then `make ingestion-logs` |
| `Task timed out` | Lambda cold start in the VPC + Bedrock embedding latency | raise the tool timeout in `module.mock_tools`; check the `bedrock-runtime` endpoint |
| `ThrottlingException` (DynamoDB / Lambda) | account concurrency limit (starter accounts: 10) | request a Lambda concurrency increase |

## 2. Agent-side failures
- HTTP 409 "waiting for approval": the thread has a pending ticket draft; resume it (approve/reject) before new
  prompts. Expected behaviour.
- HTTP 403 on resume: the user isn't in the `approvers` Cognito group.
- HTTP 500 with `checkpoint` in the log: Postgres checkpoint tables or the `agent_app` IAM login; the in-task check
  `make agent-live-test` (section 0) tests the DB login, gateway, key and tools in one go.
- Blocked turns: [guardrail-blocks](guardrail-blocks.md).

## 3. AgentCore (same image, tools through AgentCore Gateway)
`make agentcore-logs` and `make agentcore-test`. Gateway HTTP 400 `-32022` = MCP protocol version mismatch (the
client must use the version negotiated in `initialize`). VPC-mode network interfaces linger up to 8 h after a
runtime is deleted (destroy waits on them).

## 4. Verify the fix
`make evals CATEGORY=tools` (and `approval`), then `make verify-phase4`. Evals reject every draft, so no tickets
are created.
