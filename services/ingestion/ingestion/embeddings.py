"""Amazon Titan Text Embeddings V2 via Bedrock InvokeModel."""

from __future__ import annotations

import json
import os
from concurrent.futures import ThreadPoolExecutor

DEFAULT_MODEL = "amazon.titan-embed-text-v2:0"
DEFAULT_DIMENSIONS = 1024  # 256, 512 or 1024; must match the vector(N) column


class TitanEmbedder:
    def __init__(self, client=None, model_id: str | None = None, dimensions: int | None = None, workers: int = 4):
        if client is None:
            import boto3
            from botocore.config import Config

            client = boto3.client("bedrock-runtime", config=Config(retries={"max_attempts": 8, "mode": "adaptive"}))
        self.client = client
        self.model_id = model_id or os.environ.get("EMBEDDING_MODEL_ID", DEFAULT_MODEL)
        self.dimensions = int(dimensions or os.environ.get("EMBEDDING_DIMENSIONS", DEFAULT_DIMENSIONS))
        self.workers = workers

    def embed(self, text: str) -> list[float]:
        body = json.dumps({"inputText": text, "dimensions": self.dimensions, "normalize": True})
        resp = self.client.invoke_model(modelId=self.model_id, body=body, contentType="application/json", accept="application/json")
        vector = json.loads(resp["body"].read())["embedding"]
        if len(vector) != self.dimensions:
            raise ValueError(f"expected {self.dimensions} dimensions, got {len(vector)}")
        return vector

    def embed_many(self, texts: list[str]) -> list[list[float]]:
        # Titan v2 has no batch API on InvokeModel: a few parallel calls keep a 100-chunk document quick
        # without hammering the account's per-minute quota (adaptive retries absorb throttling).
        with ThreadPoolExecutor(max_workers=self.workers) as pool:
            return list(pool.map(self.embed, texts))
