"""Data access for the tool Lambdas.

Customers, orders and tickets live in three DynamoDB tables (CUSTOMERS_TABLE, ORDERS_TABLE, TICKETS_TABLE), so
each tool's IAM role can be limited to the one table (and actions) it needs. Without the environment variables
(unit tests, local runs) the synthetic data from data.py is served from memory.
"""

from __future__ import annotations

import os
from functools import lru_cache

from mock_tools.data import CUSTOMERS, ORDERS, TICKETS

_memory_tickets: dict[str, dict] = {}


class DuplicateTicket(Exception):
    def __init__(self, ticket):
        self.ticket = ticket


@lru_cache
def _table(env_name: str):
    name = os.environ.get(env_name)
    if not name:
        return None
    import boto3

    return boto3.resource("dynamodb").Table(name)


def _query_all(table, index: str, key: str, value: str) -> list[dict]:
    from boto3.dynamodb.conditions import Key

    items, kwargs = [], {"IndexName": index, "KeyConditionExpression": Key(key).eq(value)}
    while True:
        resp = table.query(**kwargs)
        items += resp.get("Items", [])
        if "LastEvaluatedKey" not in resp:
            return items
        kwargs["ExclusiveStartKey"] = resp["LastEvaluatedKey"]


def _plain(item: dict | None) -> dict | None:
    """DynamoDB returns numbers as Decimal: convert for JSON."""
    from decimal import Decimal

    def conv(v):
        if isinstance(v, Decimal):
            return int(v) if v == v.to_integral_value() else float(v)
        if isinstance(v, list):
            return [conv(x) for x in v]
        if isinstance(v, dict):
            return {k: conv(x) for k, x in v.items()}
        return v

    return None if item is None else conv(item)


# ---------------------------------------------------------------- customers (read-only)


def customer_by_id(customer_id: str) -> dict | None:
    table = _table("CUSTOMERS_TABLE")
    if table is None:
        return CUSTOMERS.get(customer_id)
    return _plain(table.get_item(Key={"customer_id": customer_id}).get("Item"))


def customer_by_email(email: str) -> dict | None:
    table = _table("CUSTOMERS_TABLE")
    if table is None:
        return next((c for c in CUSTOMERS.values() if c["email"].lower() == email), None)
    items = _query_all(table, "by_email", "email", email)
    return _plain(items[0]) if items else None


# ---------------------------------------------------------------- orders (read-only)


def orders_for(customer_id: str) -> list[dict]:
    table = _table("ORDERS_TABLE")
    if table is None:
        return [o for o in ORDERS.values() if o["customer_id"] == customer_id]
    return [_plain(o) for o in _query_all(table, "by_customer", "customer_id", customer_id)]


def order_by_id(order_id: str) -> dict | None:
    table = _table("ORDERS_TABLE")
    if table is None:
        return ORDERS.get(order_id)
    return _plain(table.get_item(Key={"order_id": order_id}).get("Item"))


# ---------------------------------------------------------------- tickets


def tickets_for(customer_id: str) -> list[dict]:
    seeded = [t for t in TICKETS.values() if t["customer_id"] == customer_id]
    table = _table("TICKETS_TABLE")
    if table is None:
        return seeded + [t for t in _memory_tickets.values() if t["customer_id"] == customer_id]
    return seeded + [_plain(t) for t in _query_all(table, "by_customer", "customer_id", customer_id)]


def put_ticket(ticket: dict) -> None:
    """Insert once; raises DuplicateTicket with the stored ticket if the id exists (idempotent retries)."""
    table = _table("TICKETS_TABLE")
    if table is None:
        if ticket["ticket_id"] in _memory_tickets:
            raise DuplicateTicket(_memory_tickets[ticket["ticket_id"]])
        _memory_tickets[ticket["ticket_id"]] = ticket
        return
    from botocore.exceptions import ClientError

    try:
        table.put_item(Item=ticket, ConditionExpression="attribute_not_exists(ticket_id)")
    except ClientError as e:
        if e.response["Error"]["Code"] != "ConditionalCheckFailedException":
            raise
        # The create_ticket role may only PutItem: report the duplicate without reading it back.
        raise DuplicateTicket({"ticket_id": ticket["ticket_id"]}) from None


def reset_for_tests() -> None:
    _memory_tickets.clear()
    _table.cache_clear()
