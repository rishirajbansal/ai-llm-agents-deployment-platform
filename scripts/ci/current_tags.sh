#!/usr/bin/env bash
# CI: print -var flags with the image tags ENV is running now, so a plan of an infrastructure change doesn't
# show every task definition changing to "latest". Tags of services that don't exist yet: PLACEHOLDER.
#   terraform plan $(ENV=dev scripts/ci/current_tags.sh)
set -uo pipefail
: "${ENV:?}"
TF="terraform -chdir=infra/envs/$ENV"
out() { $TF output -raw "$1" 2>/dev/null; }
tag() {  # tag <cluster output> <service output>
  local c s td img
  c=$(out "$1"); s=$(out "$2"); [ -n "$c" ] && [ -n "$s" ] || { echo "${PLACEHOLDER:-not-deployed}"; return; }
  td=$(aws ecs describe-services --cluster "$c" --services "$s" --query 'services[0].taskDefinition' --output text 2>/dev/null)
  img=$(aws ecs describe-task-definition --task-definition "$td" --query 'taskDefinition.containerDefinitions[0].image' --output text 2>/dev/null)
  case "$img" in *:*) echo "${img##*:}";; *) echo "${PLACEHOLDER:-not-deployed}";; esac
}
echo "-var image_tag=$(tag cluster_name service_name) -var gateway_image_tag=$(tag gateway_cluster_name gateway_service_name)" \
     "-var agent_image_tag=$(tag agent_cluster_name agent_service_name)"
