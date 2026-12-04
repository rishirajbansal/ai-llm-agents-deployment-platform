"""Test doubles: a scripted chat model (no LLM calls), an in-memory tool backend and retriever."""

from __future__ import annotations

from typing import Any

from langchain_core.language_models.chat_models import BaseChatModel
from langchain_core.messages import AIMessage
from langchain_core.outputs import ChatGeneration, ChatResult


class ScriptedChatModel(BaseChatModel):
    """Returns the scripted AIMessages in order and records what it was shown."""

    script: list = []
    seen: list = []
    bound_tools: list = []

    @property
    def _llm_type(self) -> str:
        return "scripted"

    def bind_tools(self, tools, **kwargs):
        self.bound_tools = [getattr(t, "name", t) for t in tools]
        return self

    def _generate(self, messages, stop=None, run_manager=None, **kwargs: Any) -> ChatResult:
        self.seen.append(list(messages))
        if not self.script:
            raise AssertionError("model called more often than scripted")
        msg = self.script.pop(0)
        if isinstance(msg, Exception):
            raise msg
        return ChatResult(generations=[ChatGeneration(message=msg)])


def call(name, args, id):
    return {"name": name, "args": args, "id": id, "type": "tool_call"}


def ai(text="", *tool_calls):
    return AIMessage(content=text, tool_calls=list(tool_calls))


class FakeBackend:
    name = "fake"

    def __init__(self):
        self.calls = []
        self.tickets = {}

    def call(self, tool, arguments):
        self.calls.append((tool, arguments))
        if tool == "search_docs":
            return {"results": [{"source": "s3://docs/router.md", "title": "router.md", "chunk": 0, "content": "Reboot the router.", "score": 0.81}]}
        if tool == "get_customer":
            if arguments.get("customer_id") == "C0001":
                return {"customer_id": "C0001", "name": "Ava Patel", "plan": "pro"}
            return {"error": f"customer {arguments.get('customer_id')} not found"}
        if tool == "get_orders":
            return {"customer_id": arguments["customer_id"], "orders": [{"order_id": "O1001", "status": "delivered"}]}
        if tool == "create_ticket":
            key = arguments["idempotency_key"]
            if key in self.tickets:
                return {"created": False, "duplicate": True, "ticket": self.tickets[key]}
            if not arguments.get("approved_by"):
                return {"error": "approved_by is required"}
            ticket = {"ticket_id": f"T{len(self.tickets) + 1:04d}", **{k: arguments[k] for k in ("subject", "priority", "approved_by")}}
            self.tickets[key] = ticket
            return {"created": True, "ticket": ticket}
        return {"error": f"unknown tool {tool}"}

    def creates(self):
        return [a for t, a in self.calls if t == "create_ticket"]
