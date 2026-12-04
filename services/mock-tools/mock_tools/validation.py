"""Server-side validation of every tool argument (the authoritative check; the agent validates too).

Declarative SPEC per tool: unknown fields are rejected, strings are length-limited and pattern-checked,
enums are closed, control characters are refused. Standard library only, so every tool Lambda can use it.
"""

from __future__ import annotations

import re
from typing import Any

CUSTOMER_ID = r"^C\d{4}$"
ORDER_ID = r"^O\d{4,8}$"
EMAIL = r"^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,190}\.[A-Za-z]{2,24}$"
IDEMPOTENCY_KEY = r"^[A-Za-z0-9_:.\-]{1,200}$"
APPROVER = r"^([A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,190}\.[A-Za-z]{2,24}|service:[a-z0-9-]{1,60})$"

ORDER_STATUSES = ("processing", "shipped", "delivered", "returned", "cancelled")
PRIORITIES = ("low", "normal", "high", "urgent")

_CONTROL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")


def s(required=False, pattern=None, min_len=0, max_len=200, enum=None, upper=False, lower=False, multiline=False):
    return {"type": "str", "required": required, "pattern": pattern, "min": min_len, "max": max_len,
            "enum": enum, "upper": upper, "lower": lower, "multiline": multiline}


def i(required=False, minimum=None, maximum=None, default=None):
    return {"type": "int", "required": required, "min": minimum, "max": maximum, "default": default}


SPEC: dict[str, dict[str, dict]] = {
    "search_docs": {
        "query": s(required=True, min_len=3, max_len=500),
        "k": i(minimum=1, maximum=8, default=4),
    },
    "get_customer": {
        "customer_id": s(pattern=CUSTOMER_ID, max_len=5, upper=True),
        "email": s(pattern=EMAIL, max_len=254, lower=True),
    },
    "get_orders": {
        "customer_id": s(required=True, pattern=CUSTOMER_ID, max_len=5, upper=True),
        "status": s(enum=ORDER_STATUSES, lower=True),
    },
    "get_tickets": {
        "customer_id": s(required=True, pattern=CUSTOMER_ID, max_len=5, upper=True),
    },
    "create_ticket": {
        "customer_id": s(required=True, pattern=CUSTOMER_ID, max_len=5, upper=True),
        "subject": s(required=True, min_len=3, max_len=120),
        "body": s(required=True, min_len=10, max_len=2000, multiline=True),
        "priority": s(enum=PRIORITIES, lower=True),
        "order_id": s(pattern=ORDER_ID, max_len=9, upper=True),
        "idempotency_key": s(required=True, pattern=IDEMPOTENCY_KEY, max_len=200),
        # Proof of human approval: the Lambda refuses tickets nobody approved.
        "approved_by": s(required=True, pattern=APPROVER, max_len=254),
    },
}

EXACTLY_ONE = {"get_customer": ("customer_id", "email")}


class ValidationError(ValueError):
    pass


def _str(name: str, value: Any, rule: dict) -> str:
    if not isinstance(value, str):
        raise ValidationError(f"{name} must be a string")
    value = value.strip()
    if rule["upper"]:
        value = value.upper()
    if rule["lower"]:
        value = value.lower()
    if not rule["min"] <= len(value) <= rule["max"]:
        raise ValidationError(f"{name} must be {rule['min']}-{rule['max']} characters")
    text = value.replace("\n", "").replace("\t", "") if rule["multiline"] else value
    if _CONTROL.search(text) or (not rule["multiline"] and ("\n" in value or "\t" in value)):
        raise ValidationError(f"{name} contains control characters")
    if rule["enum"] and value not in rule["enum"]:
        raise ValidationError(f"{name} must be one of {list(rule['enum'])}")
    if rule["pattern"] and not re.fullmatch(rule["pattern"], value):
        raise ValidationError(f"{name} has an invalid format")
    return value


def _int(name: str, value: Any, rule: dict) -> int:
    if isinstance(value, bool) or not isinstance(value, (int, str)):
        raise ValidationError(f"{name} must be an integer")
    try:
        value = int(value)
    except ValueError:
        raise ValidationError(f"{name} must be an integer") from None
    if (rule["min"] is not None and value < rule["min"]) or (rule["max"] is not None and value > rule["max"]):
        raise ValidationError(f"{name} must be between {rule['min']} and {rule['max']}")
    return value


def validate(tool: str, arguments: Any) -> dict:
    """Return cleaned arguments (None values dropped, defaults applied) or raise ValidationError."""
    spec = SPEC.get(tool)
    if spec is None:
        raise ValidationError(f"unknown tool {tool!r}")
    if not isinstance(arguments, dict):
        raise ValidationError("arguments must be an object")
    unknown = sorted(set(arguments) - set(spec))
    if unknown:
        raise ValidationError(f"unknown argument(s): {unknown}")
    clean = {}
    for name, rule in spec.items():
        value = arguments.get(name)
        if value is None or value == "":
            if rule["required"]:
                raise ValidationError(f"{name} is required")
            if rule.get("default") is not None:
                clean[name] = rule["default"]
            continue
        clean[name] = _str(name, value, rule) if rule["type"] == "str" else _int(name, value, rule)
    for tool_name, fields in EXACTLY_ONE.items():
        if tool == tool_name and sum(f in clean for f in fields) != 1:
            raise ValidationError(f"give exactly one of {list(fields)}")
    return clean
