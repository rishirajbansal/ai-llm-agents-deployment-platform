# mock-tools

**Phase 5:** one Lambda per tool (`<prefix>search-docs`, `get-customer`, `get-orders`, `get-tickets`, `create-ticket`),
each with its own IAM role; customers and orders are in DynamoDB (seeded by `seed.py`); every argument is validated
by `mock_tools/validation.py`; `create_ticket` requires `approved_by`; `search_docs` signs in to Postgres as
`rag_reader` with an IAM token. Package: `make tools-package`.

Synthetic support-system API for the agent, as one Lambda (infra/modules/mock-tools). No real data.

| Tool | Arguments | Notes |
|---|---|---|
| `get_customer` | `customer_id` or `email` | 40 customers, `C0001`..`C0040` |
| `get_orders` | `customer_id`, `status?` | 1-4 orders each, newest first |
| `get_tickets` | `customer_id` | seeded tickets + tickets the agent created |
| `create_ticket` | `customer_id`, `subject`, `body`, `priority?`, `order_id?`, `idempotency_key?`, `approved_by?` | written to DynamoDB; same key -> same ticket |

Customers and orders come from a fixed seed (`mock_tools/data.py`), so tests and evals see the same data every time.
Errors are returned as `{"error": "..."}` so the agent can explain them instead of failing.

Callers: the Fargate agent sends `{"tool": ..., "arguments": {...}}`; AgentCore Gateway sends the arguments as the
event and the tool name in `context.client_context.custom["bedrockAgentCoreToolName"]` (`<target>___<tool>`).
