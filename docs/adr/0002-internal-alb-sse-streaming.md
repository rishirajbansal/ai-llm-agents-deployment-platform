# ADR 0002: Internal ALB with Server-Sent Events for streaming

- Status: Accepted
- Date: 2026-11-24

## Context
LLM responses take seconds; users need tokens as they are generated. Callers are internal services.

## Decision
Expose `POST /v1/chat/stream` as Server-Sent Events behind an internal ALB. ALB idle timeout 300s,
uvicorn keep-alive 310s, target-group deregistration delay 120s and container stop timeout 120s.

## Consequences
- Works through ALB without WebSockets; simple for clients.
- Errors before the first byte return proper HTTP codes; errors mid-stream are sent as an `error` event.
- Long timeouts mean deployments take a little longer while streams drain.
