#!/usr/bin/env bash
# CI: build and push every image of ENV with TAG (the short git SHA), skipping images already in ECR, so a
# re-run of the same commit doesn't rebuild (and doesn't fail on IMMUTABLE repositories).
#   ENV=dev TAG=abc1234 scripts/ci/build_images.sh
# Needs: AWS credentials, Terraform initialised for ENV, the ECR repositories (make ecr-repos), docker buildx
# (+ QEMU for the arm64 agent image on an x86 runner).
set -euo pipefail
: "${ENV:?}" "${TAG:?}"

exists() { aws ecr describe-images --repository-name "$1" --image-ids imageTag="$TAG" >/dev/null 2>&1; }
build() {  # build <ecr repo> <make target>
  if exists "$1"; then echo ">> $1:$TAG already in ECR"; else make "$2" ENV="$ENV" TAG="$TAG"; fi
}

build "llm-api-$ENV" api-image
build "llm-gw-$ENV" gateway-image
build "agent-$ENV" agent-image
build "loadtest-$ENV" loadtest-image
make otel-image ENV="$ENV"   # mirrors the pinned ADOT collector version (skips when present)
