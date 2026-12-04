#!/usr/bin/env bash
# CI: copy the images CI built and the eval gate accepted in FROM_ENV to TO_ENV, by digest-preserving copy
# (docker buildx imagetools create): prod runs byte-for-byte what was tested in dev, it is never rebuilt.
#   FROM_ENV=dev TO_ENV=prod TAG=abc1234 scripts/ci/promote_images.sh
# Same account: works as is. Different accounts: the source repositories need a repository policy that lets
# the target account's deploy role pull (ecr:BatchGetImage, ecr:GetDownloadUrlForLayer); set FROM_ACCOUNT.
set -euo pipefail
: "${FROM_ENV:?}" "${TO_ENV:?}" "${TAG:?}" "${AWS_REGION:?}"

TO_ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
FROM_ACCOUNT="${FROM_ACCOUNT:-$TO_ACCOUNT}"
SRC="$FROM_ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
DST="$TO_ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
for reg in $(printf '%s\n' "$SRC" "$DST" | sort -u); do
  aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$reg"
done

for repo in llm-api llm-gw agent loadtest; do
  if aws ecr describe-images --repository-name "$repo-$TO_ENV" --image-ids imageTag="$TAG" >/dev/null 2>&1; then
    echo ">> $repo-$TO_ENV:$TAG already there"; continue
  fi
  echo ">> $SRC/$repo-$FROM_ENV:$TAG -> $DST/$repo-$TO_ENV:$TAG"
  docker buildx imagetools create --tag "$DST/$repo-$TO_ENV:$TAG" "$SRC/$repo-$FROM_ENV:$TAG"
done
