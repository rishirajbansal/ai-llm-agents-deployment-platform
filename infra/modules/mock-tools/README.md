# mock-tools module

Lambda (python3.13, arm64, zipped from `services/mock-tools` by `archive_file`) + DynamoDB tickets table.
Serves `get_customer`, `get_orders`, `get_tickets`, `create_ticket` to both hosting paths of the Phase 4 agent:

| Caller | How | Event shape |
|---|---|---|
| Agent on Fargate | `lambda:InvokeFunction` through the `lambda` VPC endpoint | `{"tool": "...", "arguments": {...}}` |
| AgentCore Gateway | MCP target with `gateway_iam_role` credentials | arguments only; tool name in `client_context.custom.bedrockAgentCoreToolName` |

Not in the VPC: it needs nothing there, and staying out avoids ENIs and a DynamoDB endpoint.
