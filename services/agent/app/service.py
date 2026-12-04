"""Turn-level API around the compiled graph: start a turn, or resume one that waits for approval."""

from __future__ import annotations

import json
import logging
import time
import uuid

from langchain_core.messages import AIMessage, HumanMessage, RemoveMessage, ToolMessage
from langgraph.types import Command

from app import tracing
from app.identity import Identity, service

log = logging.getLogger(__name__)


class ConflictError(Exception):
    """The request doesn't fit the thread's state (e.g. a new prompt while an approval is pending)."""


class Forbidden(Exception):
    """Authenticated, but not allowed (e.g. approving without the approvers group)."""


BLOCKED_ANSWER = "This request was blocked by the content safety policy. Rephrase it without the blocked content."


def is_guardrail_block(exc: Exception) -> bool:
    """LiteLLM answers HTTP 400 "Violated guardrail policy" when the Bedrock guardrail blocks input or output."""
    return getattr(exc, "status_code", None) == 400 and "violated guardrail policy" in str(exc).lower()


def _text(content) -> str:
    if isinstance(content, str):
        return content
    return "".join(part.get("text", "") for part in content if isinstance(part, dict))


class AgentService:
    def __init__(self, graph, max_steps: int = 12):
        self.graph = graph
        self.max_steps = max_steps

    def _config(self, thread_key: str, approver: str | None = None) -> dict:
        # recursion_limit counts graph steps (agent + tools nodes): 2 per tool round trip
        configurable = {"thread_id": thread_key}
        if approver:
            configurable["approver"] = approver
        return {"configurable": configurable, "recursion_limit": self.max_steps * 2 + 1}

    def pending_approval(self, thread_id: str, identity: Identity | None = None) -> dict | None:
        key = (identity or service("local")).thread(thread_id)
        snapshot = self.graph.get_state(self._config(key))
        for task in snapshot.tasks:
            for intr in task.interrupts:
                return {"interrupt_id": intr.id, **intr.value}
        return None

    def invoke(self, thread_id: str | None = None, prompt: str | None = None, resume: dict | None = None,
               identity: Identity | None = None) -> dict:
        identity = identity or service("local")
        # One span per turn: the model calls (gateway) and tool calls of this turn are its children in X-Ray.
        with tracing.span("agent.turn", {"agent.resume": resume is not None,
                                         "agent.caller": "service" if identity.is_service else "user"}) as sp:
            result = self._invoke(thread_id, prompt, resume, identity)
            for key in ("status", "tools_used", "seconds"):
                tracing.set_attribute(sp, f"agent.{key}", result.get(key))
            return result

    def _invoke(self, thread_id: str | None, prompt: str | None, resume: dict | None, identity: Identity) -> dict:
        thread_id = thread_id or str(uuid.uuid4())
        key = identity.thread(thread_id)  # a user can only ever reach their own threads
        config = self._config(key)
        pending = self.pending_approval(thread_id, identity)
        before = len(self.graph.get_state(config).values.get("messages", []))

        if resume is not None:
            if not pending:
                raise ConflictError(f"thread {thread_id} has no pending approval to resume")
            if not identity.can_approve:
                raise Forbidden("approving or rejecting a ticket needs the 'approvers' group")
            config = self._config(key, approver=identity.approver_id)
            graph_input = Command(resume=resume)
        elif prompt:
            if pending:
                raise ConflictError(f"thread {thread_id} is waiting for approval: send {{\"resume\": {{\"approved\": ...}}}} first")
            graph_input = {"messages": [HumanMessage(prompt)]}
        else:
            raise ValueError("send a prompt or a resume decision")

        started = time.monotonic()
        blocked = False
        try:
            self.graph.invoke(graph_input, config)
        except Exception as e:
            if not is_guardrail_block(e):
                raise
            blocked = True
            self._close_blocked_turn(config, before, resumed=resume is not None)
        state = self.graph.get_state(config)
        messages = state.values.get("messages", [])
        new = messages[before:]
        tools_used = [tc["name"] for m in new if isinstance(m, AIMessage) for tc in (m.tool_calls or [])]
        tool_results = [{"tool": m.name, "content": _short(m.content)} for m in new if isinstance(m, ToolMessage)]

        approval = self.pending_approval(thread_id, identity)
        answer = None
        if not approval and messages and isinstance(messages[-1], AIMessage):
            answer = _text(messages[-1].content)

        if blocked:
            answer = BLOCKED_ANSWER
        result = {
            "thread_id": thread_id,
            "status": "blocked" if blocked else "awaiting_approval" if approval else "completed",
            "answer": answer,
            "approval": approval,
            "tools_used": tools_used,
            # Raw tool output (customer records etc.) bypasses the model guardrail, so only trusted service
            # callers (in-task tests, AgentCore) get it; signed-in users see the guarded answer only.
            "tool_results": tool_results if identity.is_service else [],
            "seconds": round(time.monotonic() - started, 2),
        }
        result["trace_id"] = tracing.current_trace_id()  # X-Ray trace of this turn (None when tracing is off)
        log.info(json.dumps({"thread_id": thread_id, "caller": identity.subject, "status": result["status"],
                             "tools_used": tools_used, "seconds": result["seconds"], "trace_id": result["trace_id"]}))
        return result


    def _close_blocked_turn(self, config: dict, before: int, resumed: bool) -> None:
        """Leave the thread usable after a guardrail block.

        New prompt: drop the blocked message (and anything after it) so it isn't sent again with every later
        turn. Resumed approval: tool results may already exist (e.g. a created ticket), so keep them and close
        the turn with a fixed answer instead.
        """
        messages = self.graph.get_state(config).values.get("messages", [])
        if resumed:
            update = [AIMessage(BLOCKED_ANSWER)]
        else:
            update = [RemoveMessage(id=m.id) for m in messages[before:]]
        self.graph.update_state(config, {"messages": update}, as_node="agent")
        log.warning(json.dumps({"guardrail_block": True, "resumed": resumed, "removed": 0 if resumed else len(update)}))


def _short(content, limit: int = 600) -> str:
    text = _text(content)
    return text if len(text) <= limit else text[:limit] + "..."
