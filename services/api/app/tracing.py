"""OpenTelemetry tracing, exported to AWS X-Ray through the ADOT collector sidecar of the ECS task.

On when OTEL_EXPORTER_OTLP_ENDPOINT is set (Terraform sets http://127.0.0.1:4318 when the task has the collector
sidecar); off otherwise: unit tests, local runs, AgentCore Runtime (no sidecar there). Off means every helper below
is a no-op, so callers never need to check.

What gets traced:
  - every HTTP request into FastAPI (server span; continues an incoming traceparent or X-Amzn-Trace-Id)
  - every outgoing httpx call (the LiteLLM gateway, AgentCore Gateway): client span + traceparent header,
    so the gateway's own spans join the same trace
  - every boto3 call (Lambda tools, Secrets Manager, RDS token): client span + X-Amzn-Trace-Id header, so tool
    Lambdas with active tracing join the trace too
  - custom spans from span() below (agent turn, tool call), with attributes for searching in X-Ray

Trace IDs use the X-Ray format (time-based) so the same ID works in X-Ray, CloudWatch and the logs.
"""

from __future__ import annotations

import contextlib
import logging
import os

log = logging.getLogger(__name__)
_enabled = False


def setup(app, service_name: str) -> bool:
    """Configure the tracer provider and instrument FastAPI, httpx and botocore. Safe to call once at import."""
    global _enabled
    endpoint = os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT", "").rstrip("/")
    if not endpoint or os.environ.get("OTEL_SDK_DISABLED", "").lower() == "true" or _enabled:
        return _enabled
    try:
        from opentelemetry import propagate, trace
        from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
        from opentelemetry.instrumentation.botocore import BotocoreInstrumentor
        from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
        from opentelemetry.propagators.aws import AwsXRayPropagator
        from opentelemetry.propagators.composite import CompositePropagator
        from opentelemetry.sdk.extension.aws.trace import AwsXRayIdGenerator
        from opentelemetry.sdk.resources import Resource
        from opentelemetry.sdk.trace import TracerProvider
        from opentelemetry.sdk.trace.export import BatchSpanProcessor
        from opentelemetry.trace.propagation.tracecontext import TraceContextTextMapPropagator
    except ImportError as e:  # tracing must never stop the service
        log.warning("tracing disabled: %s", e)
        return False

    resource = Resource.create({
        "service.name": os.environ.get("OTEL_SERVICE_NAME", service_name),
        "deployment.environment": os.environ.get("DEPLOY_ENV", ""),
    })
    provider = TracerProvider(resource=resource, id_generator=AwsXRayIdGenerator())
    provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(endpoint=f"{endpoint}/v1/traces")))
    trace.set_tracer_provider(provider)
    # W3C traceparent for HTTP hops (LiteLLM reads it), X-Ray header for AWS services (Lambda, ALB)
    propagate.set_global_textmap(CompositePropagator([TraceContextTextMapPropagator(), AwsXRayPropagator()]))
    FastAPIInstrumentor.instrument_app(app, excluded_urls="ping,health,ready")
    # Outgoing HTTP: httpx (AgentCore Gateway backend) and httpx2, which the openai SDK 3.x (ChatOpenAI -> LiteLLM
    # gateway) uses instead of httpx. Instrumenting only httpx left the gateway calls without a traceparent header,
    # so LiteLLM started its own traces. The API service has neither client; missing modules are skipped.
    try:
        from opentelemetry.instrumentation.httpx import HTTPXClientInstrumentor

        HTTPXClientInstrumentor().instrument()
    except ImportError:
        pass
    try:
        import httpx2  # noqa: F401
        from opentelemetry.instrumentation.httpx import HTTPX2ClientInstrumentor

        HTTPX2ClientInstrumentor().instrument()
    except ImportError:
        pass
    BotocoreInstrumentor().instrument()
    _enabled = True
    log.info("tracing on: OTLP %s, service %s", endpoint, resource.attributes.get("service.name"))
    return True


@contextlib.contextmanager
def span(name: str, attributes: dict | None = None):
    """A child span of the current request (no-op when tracing is off). Yields the span (or None)."""
    if not _enabled:
        yield None
        return
    from opentelemetry import trace

    with trace.get_tracer("app").start_as_current_span(name) as s:
        for k, v in (attributes or {}).items():
            set_attribute(s, k, v)
        yield s


def set_attribute(s, key: str, value) -> None:
    if s is None or value is None:
        return
    if isinstance(value, (list, tuple)):
        value = [str(v) for v in value]
    elif not isinstance(value, (str, bool, int, float)):
        value = str(value)
    s.set_attribute(key, value)


def current_trace_id() -> str | None:
    """X-Ray formatted ID of the current trace (1-<8 hex>-<24 hex>), or None when tracing is off."""
    if not _enabled:
        return None
    from opentelemetry import trace

    ctx = trace.get_current_span().get_span_context()
    if not ctx.is_valid:
        return None
    h = f"{ctx.trace_id:032x}"
    return f"1-{h[:8]}-{h[8:]}"
