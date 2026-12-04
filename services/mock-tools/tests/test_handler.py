from types import SimpleNamespace

import boto3
import pytest
from moto import mock_aws

import handler
import seed
from mock_tools import store
from mock_tools.data import CUSTOMERS, ORDERS
from mock_tools.validation import SPEC, ValidationError, validate

APPROVED = {"idempotency_key": "thread-1:call-1", "approved_by": "sam@example.com"}


def gw_context(tool):
    return SimpleNamespace(client_context=SimpleNamespace(custom={"bedrockAgentCoreToolName": f"{tool.replace('_', '-')}___{tool}"}))


def call(tool, **arguments):
    return handler.lambda_handler({"tool": tool, "arguments": arguments})


@pytest.fixture(autouse=True)
def reset(monkeypatch):
    for v in ("TOOL_NAME", "CUSTOMERS_TABLE", "ORDERS_TABLE", "TICKETS_TABLE"):
        monkeypatch.delenv(v, raising=False)
    store.reset_for_tests()
    yield
    store.reset_for_tests()


# ---------------------------------------------------------------- validation


@pytest.mark.parametrize("tool,args,message", [
    ("get_customer", {}, "exactly one"),
    ("get_customer", {"customer_id": "C0001", "email": "a@b.co"}, "exactly one"),
    ("get_customer", {"customer_id": "C1; DROP TABLE"}, "characters"),
    ("get_customer", {"customer_id": "C1;--"}, "format"),
    ("get_customer", {"customer_id": "C0001", "role": "admin"}, "unknown argument"),
    ("get_customer", {"email": "x@y"}, "format"),
    ("get_orders", {"customer_id": "C0001", "status": "everything"}, "one of"),
    ("get_orders", {"customer_id": ["C0001"]}, "string"),
    ("search_docs", {"query": "x" * 501}, "3-500"),
    ("search_docs", {"query": "refund policy", "k": 50}, "between"),
    ("search_docs", {"query": "refund policy", "k": True}, "integer"),
    ("create_ticket", {"customer_id": "C0001", "subject": "s", "body": "long enough body", **APPROVED}, "3-120"),
    ("create_ticket", {"customer_id": "C0001", "subject": "Router", "body": "Drops every hour", "idempotency_key": "k1"}, "approved_by is required"),
    ("create_ticket", {"customer_id": "C0001", "subject": "Router", "body": "Drops every hour", "idempotency_key": "k1", "approved_by": "anyone"}, "format"),
    ("create_ticket", {"customer_id": "C0001", "subject": "Ro\x00uter", "body": "Drops every hour", **APPROVED}, "control"),
    ("create_ticket", {"customer_id": "C0001", "subject": "Router\nX", "body": "Drops every hour", **APPROVED}, "control"),
    ("create_ticket", {"customer_id": "C0001", "subject": "Router", "body": "Drops every hour", "order_id": "../../etc", **APPROVED}, "format"),
])
def test_bad_arguments_are_rejected(tool, args, message):
    with pytest.raises(ValidationError, match=message):
        validate(tool, args)
    assert message in call(tool, **args)["error"]


def test_validation_normalises():
    assert validate("get_customer", {"customer_id": " c0001 "}) == {"customer_id": "C0001"}
    assert validate("search_docs", {"query": "refunds"}) == {"query": "refunds", "k": 4}
    assert validate("create_ticket", {"customer_id": "C0001", "subject": "Router", "body": "Drops\nevery hour", "priority": "HIGH", **APPROVED})["priority"] == "high"
    assert set(SPEC) == set(handler.TOOLS)


# ---------------------------------------------------------------- tools


def test_get_customer_and_orders():
    c = CUSTOMERS["C0001"]
    assert call("get_customer", customer_id="c0001") == c
    assert call("get_customer", email=c["email"].upper()) == c
    out = handler.lambda_handler({"customer_id": "C0002"}, gw_context("get_orders"))
    assert out["orders"] and all(o["customer_id"] == "C0002" for o in out["orders"])
    assert "not found" in call("get_customer", customer_id="C9999")["error"]


def test_function_serves_only_its_own_tool(monkeypatch):
    monkeypatch.setenv("TOOL_NAME", "get_orders")
    assert "only serves 'get_orders'" in call("create_ticket", customer_id="C0001")["error"]
    assert "only serves" in handler.lambda_handler({"customer_id": "C0001"}, gw_context("get_customer"))["error"]
    assert handler.lambda_handler({"customer_id": "C0001"}, gw_context("get_orders"))["customer_id"] == "C0001"


def test_create_ticket_rules_and_idempotency():
    foreign = next(o for o in ORDERS.values() if o["customer_id"] != "C0001")
    assert "does not belong" in call("create_ticket", customer_id="C0001", subject="Refund", body="Refund please now",
                                     order_id=foreign["order_id"], **APPROVED)["error"]
    args = dict(customer_id="C0001", subject="Router drops", body="Drops every hour", **APPROVED)
    first, again = call("create_ticket", **args), call("create_ticket", **args)
    assert first["created"] and again["duplicate"] and first["ticket"]["ticket_id"] == again["ticket"]["ticket_id"]
    assert first["ticket"]["approved_by"] == "sam@example.com"
    assert first["ticket"]["ticket_id"] in [t["ticket_id"] for t in call("get_tickets", customer_id="C0001")["tickets"]]


# ---------------------------------------------------------------- DynamoDB-backed, as deployed


def _tables(ddb):
    def make(name, key, index=None):
        attrs = [{"AttributeName": key, "AttributeType": "S"}]
        kw = {}
        if index:
            attrs.append({"AttributeName": index[1], "AttributeType": "S"})
            kw["GlobalSecondaryIndexes"] = [{"IndexName": index[0], "KeySchema": [{"AttributeName": index[1], "KeyType": "HASH"}], "Projection": {"ProjectionType": "ALL"}}]
        ddb.create_table(TableName=name, BillingMode="PAY_PER_REQUEST", AttributeDefinitions=attrs, KeySchema=[{"AttributeName": key, "KeyType": "HASH"}], **kw)

    make("customers", "customer_id", ("by_email", "email"))
    make("orders", "order_id", ("by_customer", "customer_id"))
    make("tickets", "ticket_id", ("by_customer", "customer_id"))


@mock_aws
def test_seeded_dynamodb_round_trip(monkeypatch):
    monkeypatch.setenv("AWS_DEFAULT_REGION", "us-east-1")
    _tables(boto3.client("dynamodb", region_name="us-east-1"))
    for env, name in (("CUSTOMERS_TABLE", "customers"), ("ORDERS_TABLE", "orders"), ("TICKETS_TABLE", "tickets")):
        monkeypatch.setenv(env, name)
    store.reset_for_tests()

    assert seed.lambda_handler() == {"seeded": {"customers": len(CUSTOMERS), "orders": len(ORDERS)}}
    c = CUSTOMERS["C0003"]
    assert call("get_customer", email=c["email"]) == c
    orders = call("get_orders", customer_id="C0003")["orders"]
    assert sorted(o["order_id"] for o in orders) == sorted(o["order_id"] for o in ORDERS.values() if o["customer_id"] == "C0003")
    assert isinstance(orders[0]["total"], float) and isinstance(orders[0]["items"][0]["qty"], int)

    args = dict(customer_id="C0003", subject="Refund", body="Please refund the camera", **APPROVED)
    first = handler.lambda_handler(args, gw_context("create_ticket"))
    again = call("create_ticket", **args)
    assert first["created"] and again == {"created": False, "duplicate": True, "ticket": {"ticket_id": first["ticket"]["ticket_id"]}}
    assert first["ticket"]["ticket_id"] in [t["ticket_id"] for t in call("get_tickets", customer_id="C0003")["tickets"]]
