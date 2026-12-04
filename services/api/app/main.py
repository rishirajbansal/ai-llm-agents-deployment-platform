"""FastAPI service that calls Amazon Bedrock (Converse API) with streaming responses.

Endpoints
  GET  /health           liveness/readiness for the ALB and ECS
  POST /v1/chat          full response as JSON
  POST /v1/chat/stream   Server-Sent Events: delta events, then a final "done" event

Configuration (environment variables)
  MODEL_ID          Bedrock model or inference profile ID (required)
  AWS_REGION        region for the Bedrock runtime client (ECS sets this)
  SYSTEM_PROMPT     optional system prompt
  MAX_TOKENS        default max output tokens (default 1024)
  MAX_TOKENS_LIMIT  hard cap a caller may request (default 4096)
  TEMPERATURE       default temperature (default 0.3)
  LOG_LEVEL         default INFO
"""

from __future__ import annotations

import json
import logging
import os
import sys
import time
import uuid
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from typing import Any, Iterator, Literal

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError
from fastapi import FastAPI, HTTPException, Request
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field, field_validator

from app import tracing

# --------------------------------------------------------------------------- #
# Settings and logging
# --------------------------------------------------------------------------- #


@dataclass(frozen=True)
class Settings:
    model_id: str = field(default_factory=lambda: os.getenv("MODEL_ID", ""))
    region: str | None = field(default_factory=lambda: os.getenv("AWS_REGION") or os.getenv("AWS_DEFAULT_REGION"))
    system_prompt: str = field(default_factory=lambda: os.getenv("SYSTEM_PROMPT", ""))
    max_tokens: int = field(default_factory=lambda: int(os.getenv("MAX_TOKENS", "1024")))
    max_tokens_limit: int = field(default_factory=lambda: int(os.getenv("MAX_TOKENS_LIMIT", "4096")))
    temperature: float = field(default_factory=lambda: float(os.getenv("TEMPERATURE", "0.3")))
    log_level: str = field(default_factory=lambda: os.getenv("LOG_LEVEL", "INFO"))


class JsonFormatter(logging.Formatter):
    """One JSON object per line, so CloudWatch Logs Insights can query fields."""

    def format(self, record: logging.LogRecord) -> str:
        payload: dict[str, Any] = {
            "ts": self.formatTime(record, "%Y-%m-%dT%H:%M:%S"),
            "level": record.levelname,
            "msg": record.getMessage(),
        }
        payload.update(getattr(record, "fields", {}))
        if record.exc_info:
            payload["exc"] = self.formatException(record.exc_info)
        return json.dumps(payload)


def configure_logging(level: str) -> logging.Logger:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    logger = logging.getLogger("llm-api")
    logger.handlers = [handler]
    logger.setLevel(level.upper())
    logger.propagate = False
    return logger


def make_bedrock_client(region: str | None):
    return boto3.client(
        "bedrock-runtime",
        region_name=region,
        config=Config(
            retries={"max_attempts": 4, "mode": "adaptive"},  # backs off on throttling
            connect_timeout=5,
            read_timeout=120,  # gap allowed between streamed chunks
            max_pool_connections=50,
        ),
    )


# --------------------------------------------------------------------------- #
# Request / response models
# --------------------------------------------------------------------------- #


class Message(BaseModel):
    role: Literal["user", "assistant"]
    content: str = Field(min_length=1, max_length=32_000)


class ChatRequest(BaseModel):
    messages: list[Message] = Field(min_length=1, max_length=50)
    max_tokens: int | None = Field(default=None, ge=1)
    temperature: float | None = Field(default=None, ge=0.0, le=1.0)

    @field_validator("messages")
    @classmethod
    def first_message_is_user(cls, v: list[Message]) -> list[Message]:
        if v[0].role != "user":
            raise ValueError("the first message must have role 'user'")
        return v


class ChatResponse(BaseModel):
    request_id: str
    model_id: str
    text: str
    stop_reason: str | None
    usage: dict[str, int]
    trace_id: str | None = None  # X-Ray trace of this request (Phase 7; None when tracing is off)


# --------------------------------------------------------------------------- #
# App
# --------------------------------------------------------------------------- #

# Bedrock error codes -> HTTP status returned to our callers
ERROR_STATUS = {
    "ThrottlingException": 429,
    "ServiceQuotaExceededException": 429,
    "ValidationException": 400,
    "AccessDeniedException": 502,  # our IAM/model access problem, not the caller's
    "ResourceNotFoundException": 502,
    "ModelNotReadyException": 503,
    "ServiceUnavailableException": 503,
    "ModelTimeoutException": 504,
}

# Error events Bedrock can send in the middle of a stream
STREAM_ERROR_KEYS = (
    "internalServerException",
    "modelStreamErrorException",
    "validationException",
    "throttlingException",
    "serviceUnavailableException",
)


@asynccontextmanager
async def lifespan(app: FastAPI):
    settings = Settings()
    app.state.settings = settings
    app.state.log = configure_logging(settings.log_level)
    # Tests may inject a fake client before startup.
    if getattr(app.state, "bedrock", None) is None:
        app.state.bedrock = make_bedrock_client(settings.region)
    app.state.log.info("startup", extra={"fields": {"model_id": settings.model_id, "region": settings.region}})
    yield


app = FastAPI(title="LLM API", version="1.0.0", lifespan=lifespan)
tracing.setup(app, "llm-api")  # no-op unless the task has the OTel collector sidecar (OTEL_EXPORTER_OTLP_ENDPOINT)


def build_converse_args(req: ChatRequest, settings: Settings) -> dict[str, Any]:
    if not settings.model_id:
        raise HTTPException(status_code=503, detail="MODEL_ID is not configured")
    max_tokens = min(req.max_tokens or settings.max_tokens, settings.max_tokens_limit)
    args: dict[str, Any] = {
        "modelId": settings.model_id,
        "messages": [{"role": m.role, "content": [{"text": m.content}]} for m in req.messages],
        "inferenceConfig": {
            "maxTokens": max_tokens,
            "temperature": req.temperature if req.temperature is not None else settings.temperature,
        },
    }
    if settings.system_prompt:
        args["system"] = [{"text": settings.system_prompt}]
    return args


def to_http_error(err: ClientError) -> HTTPException:
    code = err.response.get("Error", {}).get("Code", "Unknown")
    status = ERROR_STATUS.get(code, 502)
    return HTTPException(status_code=status, detail={"error": code})


def request_id_for(request: Request) -> str:
    # Reuse an upstream ID if the caller sent one, so logs can be correlated end to end.
    return request.headers.get("x-request-id") or str(uuid.uuid4())


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok"}


@app.post("/v1/chat", response_model=ChatResponse)
async def chat(req: ChatRequest, request: Request) -> ChatResponse:
    settings: Settings = request.app.state.settings
    log: logging.Logger = request.app.state.log
    rid = request_id_for(request)
    args = build_converse_args(req, settings)
    started = time.perf_counter()

    try:
        resp = await run_in_threadpool(request.app.state.bedrock.converse, **args)
    except ClientError as err:
        log.warning("bedrock_error", extra={"fields": {"request_id": rid, "error": err.response.get("Error", {})}})
        raise to_http_error(err) from err
    except BotoCoreError as err:
        log.error("bedrock_unreachable", extra={"fields": {"request_id": rid, "error": str(err)}})
        raise HTTPException(status_code=503, detail={"error": "BedrockUnavailable"}) from err

    text = "".join(block.get("text", "") for block in resp["output"]["message"]["content"])
    usage = resp.get("usage", {})
    log.info(
        "chat_complete",
        extra={"fields": {
            "request_id": rid,
            "trace_id": tracing.current_trace_id(),
            "model_id": settings.model_id,
            "latency_ms": round((time.perf_counter() - started) * 1000),
            "input_tokens": usage.get("inputTokens"),
            "output_tokens": usage.get("outputTokens"),
            "stop_reason": resp.get("stopReason"),
        }},
    )
    return ChatResponse(
        request_id=rid,
        trace_id=tracing.current_trace_id(),
        model_id=settings.model_id,
        text=text,
        stop_reason=resp.get("stopReason"),
        usage={k: v for k, v in usage.items() if isinstance(v, int)},
    )


def sse(event: dict[str, Any]) -> str:
    return f"data: {json.dumps(event)}\n\n"


@app.post("/v1/chat/stream")
async def chat_stream(req: ChatRequest, request: Request) -> StreamingResponse:
    settings: Settings = request.app.state.settings
    log: logging.Logger = request.app.state.log
    rid = request_id_for(request)
    args = build_converse_args(req, settings)
    started = time.perf_counter()

    # Open the stream BEFORE sending headers, so auth/throttling/validation errors
    # come back as proper HTTP status codes instead of a 200 with an error event.
    try:
        resp = await run_in_threadpool(request.app.state.bedrock.converse_stream, **args)
    except ClientError as err:
        log.warning("bedrock_error", extra={"fields": {"request_id": rid, "error": err.response.get("Error", {})}})
        raise to_http_error(err) from err
    except BotoCoreError as err:
        log.error("bedrock_unreachable", extra={"fields": {"request_id": rid, "error": str(err)}})
        raise HTTPException(status_code=503, detail={"error": "BedrockUnavailable"}) from err

    stream = resp["stream"]

    def events() -> Iterator[str]:
        # A sync generator: Starlette iterates it in a worker thread, so the
        # blocking boto3 event stream never blocks the event loop.
        first_token_at: float | None = None
        usage: dict[str, Any] = {}
        stop_reason: str | None = None
        outcome = "complete"
        try:
            yield sse({"type": "start", "request_id": rid, "model_id": settings.model_id})
            for event in stream:
                if "contentBlockDelta" in event:
                    text = event["contentBlockDelta"].get("delta", {}).get("text")
                    if text:
                        if first_token_at is None:
                            first_token_at = time.perf_counter()
                        yield sse({"type": "delta", "text": text})
                elif "messageStop" in event:
                    stop_reason = event["messageStop"].get("stopReason")
                elif "metadata" in event:
                    usage = event["metadata"].get("usage", {})
                else:
                    for key in STREAM_ERROR_KEYS:
                        if key in event:
                            raise RuntimeError(f"{key}: {event[key].get('message', '')}")
            yield sse({"type": "done", "stop_reason": stop_reason, "usage": usage})
        except GeneratorExit:
            outcome = "client_disconnected"
            raise
        except Exception as err:  # noqa: BLE001 - report any mid-stream failure to the client
            outcome = "error"
            log.error("stream_error", extra={"fields": {"request_id": rid, "error": str(err)}})
            yield sse({"type": "error", "request_id": rid, "message": "The model stream failed. Please retry."})
        finally:
            try:
                stream.close()  # stop reading from Bedrock if the client went away
            except Exception:  # noqa: BLE001
                pass
            log.info(
                "stream_complete",
                extra={"fields": {
                    "request_id": rid,
                    "model_id": settings.model_id,
                    "outcome": outcome,
                    "time_to_first_token_ms": round((first_token_at - started) * 1000) if first_token_at else None,
                    "latency_ms": round((time.perf_counter() - started) * 1000),
                    "input_tokens": usage.get("inputTokens"),
                    "output_tokens": usage.get("outputTokens"),
                    "stop_reason": stop_reason,
                }},
            )

    return StreamingResponse(
        events(),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "X-Accel-Buffering": "no",  # disable proxy buffering if a proxy sits in front
            "X-Request-Id": rid,
        },
    )
