"""Support-system tools, one Lambda function per tool (Phase 5).

Every function runs this same code with TOOL_NAME set, and its IAM role allows only what that tool needs:
  search_docs    bedrock:InvokeModel (embedding model) + rds-db:connect as rag_reader     (VPC)
  get_customer   dynamodb:GetItem / Query on the customers table
  get_orders     dynamodb:Query on the orders table's by_customer index
  get_tickets    dynamodb:Query on the tickets table's by_customer index
  create_ticket  dynamodb:GetItem on customers + orders, PutItem on tickets (only if new)

Callers:
  * agent on Fargate, direct invoke: {"tool": "<name>", "arguments": {...}}
  * AgentCore Gateway (MCP target): the event is the arguments; the tool name is in
    context.client_context.custom["bedrockAgentCoreToolName"] as "<target>___<tool>".
A function refuses any tool other than its own, and every argument is validated (mock_tools/validation.py)
before anything is read or written. Errors come back as {"error": ...} so the agent can explain them.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
from datetime import datetime, timezone

from mock_tools import store
from mock_tools.validation import ValidationError, validate

log = logging.getLogger()
log.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

GATEWAY_TOOL_KEY = "bedrockAgentCoreToolName"
DELIMITER = "___"


class ToolError(Exception):
    """A caller error, returned as {"error": ...}."""


# ---------------------------------------------------------------- tools (arguments already validated)


def search_docs(query: str, k: int = 4) -> dict:
    from mock_tools.search import search_docs as search

    return search(query, k)


def get_customer(customer_id: str | None = None, email: str | None = None) -> dict:
    customer = store.customer_by_id(customer_id) if customer_id else store.customer_by_email(email)
    if not customer:
        raise ToolError(f"customer {customer_id or email} not found")
    return customer


def get_orders(customer_id: str, status: str | None = None) -> dict:
    orders = store.orders_for(customer_id)
    if status:
        orders = [o for o in orders if o["status"] == status]
    orders.sort(key=lambda o: o["ordered_on"], reverse=True)
    return {"customer_id": customer_id, "orders": orders}


def get_tickets(customer_id: str) -> dict:
    return {"customer_id": customer_id, "tickets": store.tickets_for(customer_id)}


def create_ticket(customer_id: str, subject: str, body: str, idempotency_key: str, approved_by: str,
                  priority: str = "normal", order_id: str | None = None) -> dict:
    if not store.customer_by_id(customer_id):
        raise ToolError(f"customer {customer_id} not found")
    if order_id:
        order = store.order_by_id(order_id)
        if not order or order["customer_id"] != customer_id:
            raise ToolError(f"order {order_id} does not belong to {customer_id}")
    # Same key -> same ticket id, so a retried or replayed approval never opens a duplicate ticket.
    ticket_id = "T" + hashlib.sha256(idempotency_key.encode()).hexdigest()[:10].upper()
    ticket = {
        "ticket_id": ticket_id, "customer_id": customer_id, "subject": subject, "body": body,
        "priority": priority or "normal", "order_id": order_id or "", "status": "open", "approved_by": approved_by,
        "created_on": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    }
    try:
        store.put_ticket(ticket)
    except store.DuplicateTicket as dup:
        return {"created": False, "duplicate": True, "ticket": dup.ticket}
    return {"created": True, "duplicate": False, "ticket": ticket}


TOOLS = {f.__name__: f for f in (search_docs, get_customer, get_orders, get_tickets, create_ticket)}


# ---------------------------------------------------------------- entry point


def _gateway_tool_name(context) -> str | None:
    custom = getattr(getattr(context, "client_context", None), "custom", None) or {}
    name = custom.get(GATEWAY_TOOL_KEY)
    if not name:
        return None
    return name.split(DELIMITER, 1)[1] if DELIMITER in name else name


def lambda_handler(event, context=None):
    event = event or {}
    tool = _gateway_tool_name(context)
    if tool:
        arguments, caller = event, "gateway"
    else:
        tool, arguments, caller = event.get("tool"), event.get("arguments") or {}, "direct"

    own = os.environ.get("TOOL_NAME")  # unset only in unit tests / local runs
    log.info(json.dumps({"tool": tool, "function_tool": own, "caller": caller,
                         "argument_keys": sorted(arguments) if isinstance(arguments, dict) else None}))
    if own and tool != own:
        return {"error": f"this function only serves {own!r}, not {tool!r}"}
    fn = TOOLS.get(tool or "")
    if fn is None:
        return {"error": f"unknown tool {tool!r}"}
    try:
        return fn(**validate(tool, arguments))
    except ValidationError as e:
        log.info(json.dumps({"tool": tool, "rejected": str(e)}))
        return {"error": f"invalid arguments: {e}"}
    except ToolError as e:
        return {"error": str(e)}
