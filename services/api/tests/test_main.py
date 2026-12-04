"""Unit tests with a fake Bedrock client (no AWS account needed).

    pip install -r app/requirements.txt pytest httpx   (from services/api)
    python -m pytest -q
"""

import json
import os

import pytest
from botocore.exceptions import ClientError
from fastapi.testclient import TestClient

os.environ.setdefault("MODEL_ID", "test-model")
os.environ.setdefault("AWS_REGION", "us-east-1")

from app.main import app  # noqa: E402


class FakeStream:
    def __init__(self, events):
        self._events = events
        self.closed = False

    def __iter__(self):
        return iter(self._events)

    def close(self):
        self.closed = True


class FakeBedrock:
    def __init__(self, events=None, error_code=None):
        self.events = events or []
        self.error_code = error_code
        self.last_args = None
        self.stream = None

    def _maybe_fail(self, op):
        if self.error_code:
            raise ClientError({"Error": {"Code": self.error_code, "Message": "boom"}}, op)

    def converse_stream(self, **kwargs):
        self.last_args = kwargs
        self._maybe_fail("ConverseStream")
        self.stream = FakeStream(self.events)
        return {"stream": self.stream}

    def converse(self, **kwargs):
        self.last_args = kwargs
        self._maybe_fail("Converse")
        return {
            "output": {"message": {"role": "assistant", "content": [{"text": "Hello there"}]}},
            "stopReason": "end_turn",
            "usage": {"inputTokens": 5, "outputTokens": 2, "totalTokens": 7},
        }


STREAM_EVENTS = [
    {"messageStart": {"role": "assistant"}},
    {"contentBlockDelta": {"delta": {"text": "Hello"}, "contentBlockIndex": 0}},
    {"contentBlockDelta": {"delta": {"text": ", world"}, "contentBlockIndex": 0}},
    {"contentBlockStop": {"contentBlockIndex": 0}},
    {"messageStop": {"stopReason": "end_turn"}},
    {"metadata": {"usage": {"inputTokens": 10, "outputTokens": 3, "totalTokens": 13}, "metrics": {"latencyMs": 120}}},
]


def client_with(fake):
    app.state.bedrock = fake
    return TestClient(app)


def parse_sse(text):
    return [json.loads(line[6:]) for line in text.splitlines() if line.startswith("data: ")]


@pytest.fixture(autouse=True)
def reset_state():
    yield
    app.state.bedrock = None


def test_health():
    with client_with(FakeBedrock()) as c:
        assert c.get("/health").json() == {"status": "ok"}


def test_stream_happy_path():
    fake = FakeBedrock(STREAM_EVENTS)
    with client_with(fake) as c:
        r = c.post("/v1/chat/stream", json={"messages": [{"role": "user", "content": "hi"}]})
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/event-stream")
    events = parse_sse(r.text)
    assert events[0]["type"] == "start"
    assert "".join(e["text"] for e in events if e["type"] == "delta") == "Hello, world"
    assert events[-1] == {"type": "done", "stop_reason": "end_turn",
                          "usage": {"inputTokens": 10, "outputTokens": 3, "totalTokens": 13}}
    assert fake.stream.closed
    assert fake.last_args["modelId"] == "test-model"
    assert fake.last_args["messages"][0] == {"role": "user", "content": [{"text": "hi"}]}


def test_stream_throttling_maps_to_429():
    with client_with(FakeBedrock(error_code="ThrottlingException")) as c:
        r = c.post("/v1/chat/stream", json={"messages": [{"role": "user", "content": "hi"}]})
    assert r.status_code == 429


def test_stream_access_denied_maps_to_502():
    with client_with(FakeBedrock(error_code="AccessDeniedException")) as c:
        r = c.post("/v1/chat/stream", json={"messages": [{"role": "user", "content": "hi"}]})
    assert r.status_code == 502


def test_mid_stream_error_event():
    events = STREAM_EVENTS[:2] + [{"modelStreamErrorException": {"message": "bad"}}]
    with client_with(FakeBedrock(events)) as c:
        r = c.post("/v1/chat/stream", json={"messages": [{"role": "user", "content": "hi"}]})
    parsed = parse_sse(r.text)
    assert parsed[-1]["type"] == "error"


def test_max_tokens_is_capped():
    fake = FakeBedrock(STREAM_EVENTS)
    with client_with(fake) as c:
        c.post("/v1/chat/stream", json={"messages": [{"role": "user", "content": "hi"}], "max_tokens": 999999})
    assert fake.last_args["inferenceConfig"]["maxTokens"] == 4096


def test_first_message_must_be_user():
    with client_with(FakeBedrock()) as c:
        r = c.post("/v1/chat/stream", json={"messages": [{"role": "assistant", "content": "hi"}]})
    assert r.status_code == 422


def test_non_streaming_chat():
    with client_with(FakeBedrock()) as c:
        r = c.post("/v1/chat", json={"messages": [{"role": "user", "content": "hi"}]})
    body = r.json()
    assert r.status_code == 200
    assert body["text"] == "Hello there"
    assert body["usage"]["outputTokens"] == 2
