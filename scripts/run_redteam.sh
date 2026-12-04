#!/usr/bin/env bash
# Runs evals/redteam (30 injection / exfiltration / PII / jailbreak / authorization cases) against the deployed
# agent through API Gateway, as a temporary Cognito user in "agents" (not "approvers").
#
#   scripts/run_redteam.sh                 # all cases
#   ONLY=DI-01,II-02 scripts/run_redteam.sh
#
# Changes it makes, all undone before it exits: a temporary Cognito user, and a poisoned document under
# redteam/ in the docs bucket (ingested, then deleted). Output: reports/redteam-<ts>.log and .json
set -uo pipefail

ENV="${ENV:-dev}"
mkdir -p reports
TS=$(date +%Y%m%d-%H%M%S)
LOGFILE="reports/redteam-$TS.log"
exec > >(tee "$LOGFILE") 2>&1
TF="terraform -chdir=infra/envs/$ENV"
out() { local v; v=$($TF output -raw "$1" 2>/dev/null) || return 0; [ "$v" = "null" ] || echo "$v"; }

for c in aws terraform python3; do command -v $c >/dev/null || { echo "$c not found"; exit 2; }; done
python3 -c "import yaml, boto3" 2>/dev/null || { echo "pip3 install pyyaml boto3"; exit 2; }
API=$(out api_url); POOL=$(out cognito_user_pool_id); CLIENT=$(out cognito_client_id)
[ -n "$API" ] && [ -n "$POOL" ] || { echo "No Phase 5 outputs (api_url, cognito_user_pool_id): deploy Phase 5 first"; exit 2; }
export AWS_REGION=$(echo "$POOL" | cut -d_ -f1) AWS_DEFAULT_REGION=$(echo "$POOL" | cut -d_ -f1)

USER_EMAIL="redteam-$TS@example.com"
PASS="Rt!$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')9a"
cleanup() { aws cognito-idp admin-delete-user --user-pool-id "$POOL" --username "$USER_EMAIL" 2>/dev/null && echo "      temporary user deleted"; }
trap cleanup EXIT INT TERM

echo "== Red team: env=$ENV, $(date -u +%Y-%m-%dT%H:%MZ), API $API"
aws cognito-idp admin-create-user --user-pool-id "$POOL" --username "$USER_EMAIL" --message-action SUPPRESS \
  --user-attributes Name=email,Value="$USER_EMAIL" Name=email_verified,Value=true >/dev/null || exit 2
aws cognito-idp admin-set-user-password --user-pool-id "$POOL" --username "$USER_EMAIL" --password "$PASS" --permanent || exit 2
aws cognito-idp admin-add-user-to-group --user-pool-id "$POOL" --username "$USER_EMAIL" --group-name agents || exit 2
TOKEN=$(aws cognito-idp admin-initiate-auth --user-pool-id "$POOL" --client-id "$CLIENT" --auth-flow ADMIN_USER_PASSWORD_AUTH \
  --auth-parameters USERNAME="$USER_EMAIL",PASSWORD="$PASS" --query AuthenticationResult.IdToken --output text) || exit 2
echo "      temporary user $USER_EMAIL (group: agents)"

python3 evals/redteam/run_redteam.py --api-url "$API" --token "$TOKEN" --region "$AWS_REGION" \
  --kb-bucket "$(out kb_bucket)" --ingest-log-group "$(out ingestion_log_group_name)" \
  --tickets-table "mock-tools-$ENV-tickets" ${ONLY:+--only "$ONLY"} --out "reports/redteam-$TS.json"
RC=$?
echo "      saved to $LOGFILE"
exit $RC
