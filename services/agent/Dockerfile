# syntax=docker/dockerfile:1
# One image for both hosting paths: Fargate (ARM64 task) and AgentCore Runtime (ARM64 only).
# Build: docker buildx build --platform linux/arm64 -t <repo>:<tag> --push services/agent
#
# Cross-build without QEMU: the "deps" stage runs on the build machine's own architecture and downloads
# prebuilt wheels for the target architecture (pip --platform). The final stage only copies files and runs
# no commands, so an x86 laptop can build the arm64 image without emulation.

FROM --platform=$BUILDPLATFORM python:3.13-slim AS deps
ARG TARGETARCH
COPY requirements.txt /tmp/requirements.txt
RUN set -eu; \
    case "$TARGETARCH" in arm64) ARCH=aarch64 ;; amd64) ARCH=x86_64 ;; *) echo "unsupported $TARGETARCH"; exit 1 ;; esac; \
    pip install --no-cache-dir --disable-pip-version-check --target /opt/deps \
      --implementation cp --python-version 3.13 --only-binary=:all: \
      --platform manylinux_2_28_$ARCH --platform manylinux_2_17_$ARCH --platform manylinux2014_$ARCH \
      -r /tmp/requirements.txt

FROM python:3.13-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PYTHONPATH=/opt/deps HOME=/tmp
WORKDIR /app
COPY --from=deps /opt/deps /opt/deps
COPY app ./app
COPY phase4_test.py .

# Numeric non-root user: no useradd (a RUN step would need emulation on x86 builders).
USER 10001:10001

# AgentCore Runtime contract: 0.0.0.0:8080, GET /ping, POST /invocations
EXPOSE 8080
CMD ["python", "-m", "uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8080", "--workers", "1", "--timeout-keep-alive", "75"]
