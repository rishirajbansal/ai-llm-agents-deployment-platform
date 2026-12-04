"""HTTP entry point. Implements the AgentCore Runtime contract, which Fargate's ALB can use as-is:

    GET  /ping          health ("Healthy")
    POST /invocations   {"prompt": "..."}                      start a turn
                        {"resume": {"approved": true, ...}}   answer a pending approval
                        "thread_id" optional; on AgentCore it defaults to the runtime session id header.
Listens on 0.0.0.0:8080. The graph is built on first use, so /ping answers while dependencies warm up.
"""

from __future__ import annotations

import logging
import os
import threading
import time

from fastapi import FastAPI, HTTPException, Request
from pydantic import BaseModel, Field

from app import tracing
from app.config import settings
from app.identity import Unauthenticated, from_request
from app.service import AgentService, ConflictError, Forbidden

logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO"), format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("agent")

SESSION_HEADER = "x-amzn-bedrock-agentcore-runtime-session-id"

app = FastAPI(title="support-agent")
tracing.setup(app, "support-agent")  # no-op unless the task has the OTel collector sidecar (OTEL_EXPORTER_OTLP_ENDPOINT)
_service: AgentService | None = None
_lock = threading.Lock()
_init_error: str | None = None


class Invocation(BaseModel):
    action: str | None = None  # "diagnostics": dependency checks instead of an agent turn
    prompt: str | None = Field(default=None, max_length=8000)
    thread_id: str | None = Field(default=None, max_length=200)
    resume: dict | None = None


def build_service() -> AgentService:
    from langchain_openai import ChatOpenAI

    from app.backends import build_backend
    from app.config import resolve_gateway_key
    from app.graph import build_graph
    from app import db

    s = settings()
    t0 = time.monotonic()

    def step(name):
        log.info("init: %s (%.1fs)", name, time.monotonic() - t0)

    step(f"start hosting={s.hosting} tools={s.tool_backend}")
    api_key = resolve_gateway_key(s)
    step("gateway key read from Secrets Manager")
    llm = ChatOpenAI(
        base_url=f"{s.gateway_url.rstrip('/')}/v1",
        api_key=api_key,
        model=s.model,
        temperature=0.2,
        timeout=120,
        max_retries=2,
    )

    if s.checkpointer == "memory":
        from langgraph.checkpoint.memory import InMemorySaver

        checkpointer = InMemorySaver()
    else:
        from langgraph.checkpoint.postgres import PostgresSaver
        from psycopg.rows import dict_row

        db.ensure_database(s.checkpoint_db)
        step("checkpoint database exists")
        checkpointer = PostgresSaver(db.pool(s.checkpoint_db, max_size=10, autocommit=True, prepare_threshold=0, row_factory=dict_row))
        checkpointer.setup()  # idempotent migrations
        step("checkpoint tables ready")

    log.info("agent ready: hosting=%s tools=%s model=%s checkpointer=%s", s.hosting, s.tool_backend, s.model, s.checkpointer)
    return AgentService(build_graph(llm, build_backend(s), checkpointer), max_steps=s.max_steps)


def get_service() -> AgentService:
    global _service, _init_error
    if _service is None:
        with _lock:
            if _service is None:
                try:
                    _service = build_service()
                    _init_error = None
                except Exception as e:  # report config problems on /invocations, keep retrying next time
                    _init_error = f"{type(e).__name__}: {e}"
                    log.exception("agent initialisation failed")
                    raise HTTPException(503, f"agent not ready: {_init_error}")
    return _service


@app.get("/ping")
def ping():
    return {"status": "Healthy"}


@app.get("/ready")
def ready():
    get_service()
    s = settings()
    return {"status": "ready", "hosting": s.hosting, "tool_backend": s.tool_backend, "model": s.model}


@app.get("/diagnostics")
def diagnostics_route(request: Request):
    try:
        identity = from_request(request.headers, request.client.host if request.client else None)
    except Unauthenticated as e:
        raise HTTPException(401, str(e))
    if not identity.is_service:
        raise HTTPException(403, "diagnostics are for service callers only")
    from app import diagnostics

    return diagnostics.run()


@app.post("/invocations")
def invocations(body: Invocation, request: Request):
    try:
        identity = from_request(request.headers, request.client.host if request.client else None)
    except Unauthenticated as e:
        raise HTTPException(401, str(e))
    if body.action == "diagnostics":  # AgentCore exposes only /invocations
        if not identity.is_service:
            raise HTTPException(403, "diagnostics are for service callers only")
        from app import diagnostics

        return diagnostics.run()
    service = get_service()
    thread_id = body.thread_id or request.headers.get(SESSION_HEADER)
    try:
        return service.invoke(thread_id=thread_id, prompt=body.prompt, resume=body.resume, identity=identity)
    except ConflictError as e:
        raise HTTPException(409, str(e))
    except Forbidden as e:
        raise HTTPException(403, str(e))
    except ValueError as e:
        raise HTTPException(400, str(e))
