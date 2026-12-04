#!/usr/bin/env bash
# CI: deploy every phase of ENV with the images tagged TAG (already in ENV's ECR), then the steps Terraform
# doesn't do: tenant virtual keys (one-off gateway task), knowledge-base upload, outputs.
#   ENV=dev TAG=abc1234def56 OTEL_VERSION=v0.47.0 scripts/ci/deploy_env.sh
# Needs: AWS credentials, Terraform initialised for ENV, Python 3 with pip.
set -euo pipefail
: "${ENV:?}" "${TAG:?}" "${OTEL_VERSION:?}"
TF="terraform -chdir=infra/envs/$ENV"

echo "::group::Lambda packages"
make ingestion-package tools-package ENV="$ENV"
echo "::endgroup::"

echo "::group::terraform apply ($ENV, images :$TAG)"
$TF apply -input=false -auto-approve -lock-timeout=10m \
  -var image_tag="$TAG" -var gateway_image_tag="$TAG" -var agent_image_tag="$TAG" -var loadtest_image_tag="$TAG" \
  -var otel_collector_tag="$OTEL_VERSION"
echo "::endgroup::"

echo "::group::tenants, knowledge base, outputs"
aws ecs wait services-stable --cluster "$($TF output -raw gateway_cluster_name)" --services "$($TF output -raw gateway_service_name)"
make gateway-tenants ENV="$ENV"   # one-off gateway task; idempotent (creates only what is missing)
if $TF output -raw kb_bucket >/dev/null 2>&1; then make kb-upload ENV="$ENV"; fi
make tf-outputs ENV="$ENV"
echo "::endgroup::"
