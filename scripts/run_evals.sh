#!/usr/bin/env bash
# Runs the agent eval set (evals/agent/dataset.yaml, ~50 questions with expected answers) against the deployed
# agent through API Gateway, as a temporary Cognito user in "agents" and "approvers" (to reject ticket drafts).
#
#   scripts/run_evals.sh                       # all cases
#   ONLY=kb-01,ap-01 scripts/run_evals.sh      # some cases
#   CATEGORY=tools scripts/run_evals.sh        # one category
#   JUDGE=1 scripts/run_evals.sh               # also grade with an LLM judge (Bedrock, from this machine)
#
# Changes it makes, undone before it exits: a temporary Cognito user. Ticket drafts are rejected, never created.
# Output: reports/eval-<ts>.md / .json / .log. Exit code 1 when below the thresholds in dataset.yaml.
set -uo pipefail

ENV="${ENV:-dev}"
mkdir -p reports
TS=$(date +%Y%m%d-%H%M%S)
LOGFILE="reports/eval-$TS.log"
exec > >(tee "$LOGFILE") 2>&1
TF="terraform -chdir=infra/envs/$ENV"
out() { local v; v=$($TF output -raw "$1" 2>/dev/null) || return 0; [ "$v" = "null" ] || echo "$v"; }

for c in aws terraform python3; do command -v $c >/dev/null || { echo "$c not found"; exit 2; }; done
python3 -c "import yaml" 2>/dev/null || { echo "pip3 install pyyaml"; exit 2; }
[ "${JUDGE:-0}" = "1" ] && { python3 -c "import boto3" 2>/dev/null || { echo "pip3 install boto3 (needed for JUDGE=1)"; exit 2; }; }
API=$(out api_url); POOL=$(out cognito_user_pool_id); CLIENT=$(out cognito_client_id)
[ -n "$API" ] && [ -n "$POOL" ] || { echo "No Phase 5 outputs (api_url, cognito_user_pool_id): deploy Phase 5 first (make tf-outputs)"; exit 2; }
export AWS_REGION=$(echo "$POOL" | cut -d_ -f1) AWS_DEFAULT_REGION=$(echo "$POOL" | cut -d_ -f1)

USER_EMAIL="eval-$TS@example.com"
PASS="Ev!$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')7b"
cleanup() { aws cognito-idp admin-delete-user --user-pool-id "$POOL" --username "$USER_EMAIL" 2>/dev/null && echo "      temporary user deleted"; }
trap cleanup EXIT INT TERM

echo "== Agent evals: env=$ENV, $(date -u +%Y-%m-%dT%H:%MZ), API $API"
aws cognito-idp admin-create-user --user-pool-id "$POOL" --username "$USER_EMAIL" --message-action SUPPRESS \
  --user-attributes Name=email,Value="$USER_EMAIL" Name=email_verified,Value=true >/dev/null || exit 2
aws cognito-idp admin-set-user-password --user-pool-id "$POOL" --username "$USER_EMAIL" --password "$PASS" --permanent || exit 2
for g in agents approvers; do
  aws cognito-idp admin-add-user-to-group --user-pool-id "$POOL" --username "$USER_EMAIL" --group-name $g || exit 2
done
TOKEN=$(aws cognito-idp admin-initiate-auth --user-pool-id "$POOL" --client-id "$CLIENT" --auth-flow ADMIN_USER_PASSWORD_AUTH \
  --auth-parameters USERNAME="$USER_EMAIL",PASSWORD="$PASS" --query AuthenticationResult.IdToken --output text) || exit 2
echo "      temporary user $USER_EMAIL (groups: agents, approvers)"

python3 evals/agent/run_evals.py --api-url "$API" --token "$TOKEN" --region "$AWS_REGION" \
  ${ONLY:+--only "$ONLY"} ${CATEGORY:+--category "$CATEGORY"} ${WORKERS:+--workers "$WORKERS"} \
  $([ "${JUDGE:-0}" = "1" ] && echo --judge) --out "reports/eval-$TS"
RC=$?
echo "      X-Ray: paste a trace_id from the report into $(out xray_traces_url)"
echo "      saved to $LOGFILE"
exit $RC
