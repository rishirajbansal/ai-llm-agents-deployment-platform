# LiteLLM proxy with this repo's config baked in.
# The tasks have no internet route, so the image is pushed to ECR instead of pulled from ghcr.io at runtime.
# Pinned release: every commit builds the same gateway, and an upstream change arrives only through a reviewed
# bump of this line (then run make gateway-test and the release gate). Releases are cosign-signed:
# https://github.com/BerriAI/litellm/releases. Override for a trial build: --build-arg LITELLM_IMAGE=...
ARG LITELLM_IMAGE=ghcr.io/berriai/litellm:v1.106.6
FROM ${LITELLM_IMAGE}

# No internet egress: use the model cost map bundled in the image instead of downloading it at startup.
ENV LITELLM_LOCAL_MODEL_COST_MAP=True \
    PYTHONUNBUFFERED=1

# Phase 7: LiteLLM's "otel" callback needs the OpenTelemetry SDK and OTLP/HTTP exporter; install only if the base
# image lacks them (keeps LiteLLM's own pins when present). Built for the task's own platform, so no emulation.
RUN python -c "import opentelemetry.sdk, opentelemetry.exporter.otlp.proto.http" 2>/dev/null || \
    pip install --no-cache-dir "opentelemetry-sdk==1.45.3" "opentelemetry-exporter-otlp-proto-http==1.45.3" || \
    pip install --no-cache-dir --user "opentelemetry-sdk==1.45.3" "opentelemetry-exporter-otlp-proto-http==1.45.3"

COPY config.yaml /app/config.yaml
# Entrypoint wrapper: picks the database sign-in (IAM token or password) at every start, then starts the proxy
# the way the base image does (its docker/prod_entrypoint.sh when present, else the litellm CLI; see db_auth.py).
# It needs psycopg and boto3: install psycopg only if the base image lacks it. The ls/which lines show in the build
# log which start command this base image offers.
COPY db_auth.py /app/db_auth.py
RUN (ls -l /app/docker/*entrypoint* 2>/dev/null || echo "no /app/docker/*entrypoint*"); (command -v litellm || echo "no litellm CLI on PATH"); \
    python3 -c "import psycopg" 2>/dev/null || pip install --no-cache-dir "psycopg[binary]>=3.2,<4" || pip install --no-cache-dir --user "psycopg[binary]>=3.2,<4"; \
    python3 -c "import psycopg, boto3; print('db_auth deps ok')"
COPY tenant_cache.py /app/tenant_cache.py
COPY cost_logger.py /app/cost_logger.py
COPY smoke_test.py /app/smoke_test.py
COPY phase2_test.py /app/phase2_test.py
COPY phase3_test.py /app/phase3_test.py
COPY phase6_test.py /app/phase6_test.py
COPY benchmark/ /app/benchmark/
COPY tenants/ /app/tenants/

EXPOSE 4000

# db_auth.py decides the database sign-in, then runs the base image's entrypoint with these arguments.
ENTRYPOINT ["python3", "/app/db_auth.py"]
CMD ["--config", "/app/config.yaml", "--port", "4000", "--num_workers", "1"]
