# api

FastAPI service that calls Amazon Bedrock (Converse / ConverseStream) and streams responses as
Server-Sent Events.

| Endpoint | Description |
|---|---|
| `GET /health` | Health check for the ALB and ECS |
| `POST /v1/chat` | Full response as JSON |
| `POST /v1/chat/stream` | SSE stream: `start`, `delta`..., `done` (or `error`) |

```bash
pip install -r app/requirements.txt pytest httpx
python -m pytest -q
MODEL_ID=<bedrock-model-id> AWS_REGION=us-east-1 uvicorn app.main:app --port 8080   # needs AWS credentials
python -m app.client "Hello"                                                        # streams from localhost
```

Configuration: `MODEL_ID`, `AWS_REGION`, `SYSTEM_PROMPT`, `MAX_TOKENS`, `MAX_TOKENS_LIMIT`, `TEMPERATURE`, `LOG_LEVEL`.
