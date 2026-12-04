#!/usr/bin/env bash
# CI: wait until the API, gateway and agent services of ENV finished deploying TAG, and fail if one of them
# was rolled back (circuit breaker, or a deployment alarm during a blue/green bake time).
#   ENV=prod TAG=abc1234 TIMEOUT_MIN=45 scripts/ci/wait_deployments.sh
set -uo pipefail
: "${ENV:?}" "${TAG:?}"
TF="terraform -chdir=infra/envs/$ENV"
out() { $TF output -raw "$1" 2>/dev/null; }
deadline=$(( $(date +%s) + ${TIMEOUT_MIN:-45} * 60 ))
rc=0
for pair in "cluster_name service_name" "gateway_cluster_name gateway_service_name" "agent_cluster_name agent_service_name"; do
  set -- $pair; c=$(out "$1"); s=$(out "$2"); [ -n "$c" ] && [ -n "$s" ] || continue
  echo ">> $s"
  while :; do
    read -r n state td < <(aws ecs describe-services --cluster "$c" --services "$s" --query \
      'services[0].[length(deployments), deployments[?status==`PRIMARY`] | [0].rolloutState, deployments[?status==`PRIMARY`] | [0].taskDefinition]' --output text)
    img=$(aws ecs describe-task-definition --task-definition "$td" --query 'taskDefinition.containerDefinitions[0].image' --output text)
    echo "   $(date -u +%H:%M:%S) deployments=$n primary=$state image=${img##*/}"
    if [ "$n" = "1" ] && [ "$state" = "COMPLETED" ]; then
      case "$img" in *":$TAG") echo "   done";; *) echo "::error::$s runs $img, not :$TAG: the deployment was rolled back"; rc=1;; esac
      break
    fi
    [ "$state" = "FAILED" ] && { echo "::error::$s deployment FAILED"; rc=1; break; }
    [ "$(date +%s)" -lt "$deadline" ] || { echo "::error::$s not done after ${TIMEOUT_MIN:-45} min"; rc=1; break; }
    sleep 30
  done
done
exit $rc
