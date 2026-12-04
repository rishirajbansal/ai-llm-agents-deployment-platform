"""app/tracing.py: off by default (no-op helpers); with the SDK, spans carry the agent turn and tool calls."""

import importlib

import pytest

from app import tracing


def test_off_without_endpoint(monkeypatch):
    monkeypatch.delenv("OTEL_EXPORTER_OTLP_ENDPOINT", raising=False)
    mod = importlib.reload(tracing)
    assert mod.setup(object(), "x") is False
    with mod.span("anything", {"a": 1}) as s:
        assert s is None
    assert mod.current_trace_id() is None


def test_turn_and_tool_spans_with_xray_trace_id(monkeypatch):
    pytest.importorskip("opentelemetry.sdk")
    pytest.importorskip("opentelemetry.sdk.extension.aws")
    from opentelemetry import trace
    from opentelemetry.sdk.extension.aws.trace import AwsXRayIdGenerator
    from opentelemetry.sdk.trace import TracerProvider
    from opentelemetry.sdk.trace.export import SimpleSpanProcessor
    from opentelemetry.sdk.trace.export.in_memory_span_exporter import InMemorySpanExporter

    exporter = InMemorySpanExporter()
    provider = TracerProvider(id_generator=AwsXRayIdGenerator())
    provider.add_span_processor(SimpleSpanProcessor(exporter))
    monkeypatch.setattr(trace, "get_tracer", lambda name, *a, **k: provider.get_tracer(name))
    monkeypatch.setattr(tracing, "_enabled", True)

    from app.backends import LambdaBackend
    from app.service import AgentService
    from tests.fakes import FakeBackend, ScriptedChatModel, ai, call
    from app.graph import build_graph
    from langgraph.checkpoint.memory import InMemorySaver

    class FakeLambda:
        def invoke(self, **kw):
            import io
            return {"Payload": io.BytesIO(b'{"customer_id": "C0001"}')}

    backend = LambdaBackend("mock-tools-dev-", client=FakeLambda())
    model = ScriptedChatModel(script=[ai("", call("get_customer", {"customer_id": "C0001"}, "t1")), ai("Done.")])
    service = AgentService(build_graph(model, backend, InMemorySaver()))
    out = service.invoke(prompt="who is C0001?")

    spans = {s.name: s for s in exporter.get_finished_spans()}
    turn, tool = spans["agent.turn"], spans["tool.call"]
    assert tool.parent.span_id == turn.context.span_id, "the tool call is a child of the turn"
    assert tool.attributes["tool.name"] == "get_customer" and tool.attributes["tool.backend"] == "lambda"
    assert turn.attributes["agent.status"] == "completed" and list(turn.attributes["agent.tools_used"]) == ["get_customer"]
    h = f"{turn.context.trace_id:032x}"
    assert out["trace_id"] == f"1-{h[:8]}-{h[8:]}"
    assert FakeBackend  # fakes import stays valid
