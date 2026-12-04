#!/usr/bin/env bash
# Phase 2 check: LiteLLM gateway, tenant keys and budgets (RDS Postgres), cache and rate limits (ElastiCache Redis),
# and a real failover test. Run from the repo root in Git Bash or WSL, logged in to the AWS account, after
# deploying a gateway image that contains gateway/phase2_test.py (make deploy).
#
#   scripts/verify_phase2.sh                   # infra checks + in-task test + failover test
#   SKIP_FAILOVER=1 scripts/verify_phase2.sh   # without the failover test
#
# Changes it makes, all undone before it exits:
#   - phase2_test.py creates two test teams and four keys inside LiteLLM and deletes them
#   - the failover test adds an inline IAM Deny ("phase2-failover-test") on the gateway task role for the primary
#     `fast` model for about a minute, then removes it (also on Ctrl-C or error)
# Needs the Session Manager plugin for ECS Exec. Paste the whole output back for review; it holds no secrets.
set -uo pipefail

ENV="${ENV:-dev}"
# Keep a copy of everything printed in reports/ (git-ignored), so it can be reviewed without copy-paste.
mkdir -p reports
LOGFILE="reports/verify-phase2-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee "$LOGFILE") 2>&1
TF="terraform -chdir=infra/envs/$ENV"
pass=0; warn=0; fail=0
ok()   { echo "PASS  $*"; pass=$((pass+1)); }
wn()   { echo "WARN  $*"; warn=$((warn+1)); }
bad()  { echo "FAIL  $*"; fail=$((fail+1)); }
info() { echo "      $*"; }
out()  { $TF output -raw "$1" 2>/dev/null; }

echo "== Phase 2 check: env=$ENV, $(date -u +%Y-%m-%dT%H:%MZ)"
for c in aws terraform session-manager-plugin; do command -v $c >/dev/null || { echo "$c not found"; exit 2; }; done
aws sts get-caller-identity >/dev/null 2>&1 || { echo "AWS CLI not logged in"; exit 2; }
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
GW_REPO=$(out gateway_ecr_repository_url)
[ -n "$GW_REPO" ] || { echo "No gateway outputs in infra/envs/$ENV: is Phase 2 deployed?"; exit 2; }
export AWS_REGION=$(echo "$GW_REPO" | cut -d. -f4) AWS_DEFAULT_REGION=$(echo "$GW_REPO" | cut -d. -f4)
CLUSTER=$(out gateway_cluster_name); SERVICE=$(out gateway_service_name)
info "account $ACCOUNT, region $AWS_REGION, $CLUSTER/$SERVICE"

echo; echo "== 1. Gateway service"
read -r DESIRED RUNNING ROLLOUT TD < <(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].[desiredCount,runningCount,deployments[?status==`PRIMARY`]|[0].rolloutState,taskDefinition]' --output text)
info "desired=$DESIRED running=$RUNNING rollout=$ROLLOUT"
[ "$RUNNING" -ge 1 ] 2>/dev/null && [ "$RUNNING" = "$DESIRED" ] && ok "gateway tasks running ($RUNNING/$DESIRED)" || bad "gateway running $RUNNING of $DESIRED"
[ "$ROLLOUT" = "COMPLETED" ] && ok "last gateway deployment completed" || bad "rollout state $ROLLOUT"
TG=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].loadBalancers[0].targetGroupArn' --output text)
HEALTH=$(aws elbv2 describe-target-health --target-group-arn "$TG" --query 'TargetHealthDescriptions[].TargetHealth.State' --output text)
if [ -n "$HEALTH" ] && ! echo "$HEALTH" | tr '\t' '\n' | grep -qvx healthy; then ok "gateway targets healthy"; else bad "gateway targets: $HEALTH"; fi
IMAGE=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.containerDefinitions[0].image' --output text)
ENVN=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.containerDefinitions[0].environment[].name' --output text)
SECN=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.containerDefinitions[0].secrets[].name' --output text)
ROLE=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.taskRoleArn' --output text | awk -F/ '{print $NF}')
info "image $IMAGE"
for v in DATABASE_HOST DATABASE_SSLMODE REDIS_HOST REDIS_SSL; do echo "$ENVN" | grep -qw "$v" && ok "env $v set" || bad "env $v missing"; done
for v in LITELLM_MASTER_KEY REDIS_PASSWORD; do echo "$SECN" | grep -qw "$v" && ok "secret $v injected from Secrets Manager" || bad "secret $v missing"; done
# Database sign-in: gateway/db_auth.py picks it at every start (IAM token, or the password once, then grants
# rds_iam) and logs one line {"event": "db_auth", "mode": ...}. The task needs both: the password secret and
# rds-db:connect for the litellm user.
echo "$SECN" | grep -qw DATABASE_PASSWORD && ok "secret DATABASE_PASSWORD injected (first start / fallback)" || bad "secret DATABASE_PASSWORD missing"
DBUSER_ARNS=$(for p in $(aws iam list-role-policies --role-name "$ROLE" --query 'PolicyNames' --output text); do
  aws iam get-role-policy --role-name "$ROLE" --policy-name "$p" --output json \
    --query 'PolicyDocument.Statement[?contains(to_string(Action), `rds-db:connect`)].Resource'; done | tr -d '[]", ' | grep rds-db)
echo "$DBUSER_ARNS" | grep -q ":dbuser:.*/litellm$" && ok "task role has rds-db:connect for the litellm user" || bad "task role lacks rds-db:connect for dbuser/<resource id>/litellm"
DBAUTH=$(aws logs filter-log-events --log-group-name "$(out gateway_log_group_name)" --start-time $(( ($(date +%s) - 86400) * 1000 )) \
  --filter-pattern '{ $.event = "db_auth" && $.mode = * }' --query 'events[-1].message' --output text 2>/dev/null)
DBMODE=$(echo "$DBAUTH" | python3 -c "import json,sys; print(json.loads(sys.stdin.read()).get('mode',''))" 2>/dev/null)
case "$DBMODE" in
  iam)      ok "database sign-in: RDS IAM token (last start)" ;;
  password) wn "database sign-in: password (last start): $(echo "$DBAUTH" | python3 -c "import json,sys; print(json.loads(sys.stdin.read()).get('reason',''))" 2>/dev/null)" ;;
  *)        wn "no db_auth line in the gateway logs of the last 24 h (image older than Phase 8?)" ;;
esac
GRANTED=$(aws iam get-role-policy --role-name "$ROLE" --policy-name app --query 'PolicyDocument.Statement[0].Resource' --output text 2>/dev/null | tr '\t' '\n')
MISSING=0
for m in $(grep -E '^ +model: bedrock/' gateway/config.yaml | awk '{print $2}' | sed 's#^bedrock/##; s#^converse/##'); do
  echo "$GRANTED" | grep -q "/$m\$" && info "IAM allows $m" || { info "IAM does NOT allow $m"; MISSING=$((MISSING+1)); }
done
[ "$MISSING" = 0 ] && ok "IAM covers every Bedrock model in gateway/config.yaml" || bad "$MISSING Bedrock model(s) in the config are not in the task role policy"

echo; echo "== 2. Postgres (RDS)"
read -r DBST ENC PUB MAZ ENG < <(aws rds describe-db-instances --db-instance-identifier "llm-gw-$ENV" \
  --query 'DBInstances[0].[DBInstanceStatus,StorageEncrypted,PubliclyAccessible,MultiAZ,EngineVersion]' --output text 2>/dev/null)
info "status=$DBST encrypted=$ENC public=$PUB multiAZ=$MAZ postgres=$ENG"
[ "$DBST" = "available" ] && ok "RDS available" || bad "RDS status $DBST"
[ "$ENC" = "True" ] && ok "RDS storage encrypted" || bad "RDS storage not encrypted"
[ "$PUB" = "False" ] && ok "RDS not publicly accessible" || bad "RDS publicly accessible"

echo; echo "== 3. Redis (ElastiCache)"
read -r RST TRANS AUTH REST < <(aws elasticache describe-replication-groups --replication-group-id "llm-gw-$ENV" \
  --query 'ReplicationGroups[0].[Status,TransitEncryptionEnabled,AuthTokenEnabled,AtRestEncryptionEnabled]' --output text 2>/dev/null)
info "status=$RST tls=$TRANS auth=$AUTH at-rest=$REST"
[ "$RST" = "available" ] && ok "Redis available" || bad "Redis status $RST"
[ "$TRANS" = "True" ] && [ "$AUTH" = "True" ] && ok "Redis TLS + AUTH token" || bad "Redis TLS/AUTH not both on"
[ "$REST" = "True" ] && ok "Redis encrypted at rest" || bad "Redis not encrypted at rest"

TASK=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$SERVICE" --query 'taskArns[0]' --output text)
exec_in() { aws ecs execute-command --cluster "$CLUSTER" --task "$TASK" --container litellm --interactive --command "$1"; }

echo; echo "== 4. Behaviour test inside the gateway task (phase2_test.py)"
exec_in "python3 /app/phase2_test.py" 2>&1 | tee /tmp/phase2_test.out | grep -vE '^(Starting|Exiting|The Session Manager plugin)' 
if grep -q "0 failed" /tmp/phase2_test.out; then ok "in-task behaviour test passed"
elif grep -q "No such file" /tmp/phase2_test.out; then bad "phase2_test.py not in the running image: run make deploy ENV=$ENV first"
else bad "in-task behaviour test has failures (see above)"; fi
  
if [ "${SKIP_FAILOVER:-0}" != "1" ]; then
  echo; echo "== 5. Failover: deny the primary fast model in IAM, expect the fallback to serve"
  PRIMARY=$(awk '/model_name: fast$/{f=1} f&&/model:/{print $2; exit}' gateway/config.yaml | sed 's#^bedrock/##; s#^converse/##')
  BASE=$(echo "$PRIMARY" | sed -E 's/^(us|eu|apac|global|jp|au|ca|in)\.//')
  info "primary fast model: $PRIMARY"
  POLICY=$(cat <<JSON
{"Version":"2012-10-17","Statement":[{"Sid":"Phase2FailoverTest","Effect":"Deny",
 "Action":["bedrock:InvokeModel","bedrock:InvokeModelWithResponseStream"],
 "Resource":["arn:aws:bedrock:*:$ACCOUNT:inference-profile/$PRIMARY","arn:aws:bedrock:*::foundation-model/$BASE"]}]}
JSON
)
  cleanup() { aws iam delete-role-policy --role-name "$ROLE" --policy-name phase2-failover-test 2>/dev/null && info "removed the temporary IAM deny"; }
  trap cleanup EXIT INT TERM
  aws iam put-role-policy --role-name "$ROLE" --policy-name phase2-failover-test --policy-document "$POLICY" \
    && info "temporary deny added; waiting 30 s for IAM to apply" && sleep 30
  exec_in "python3 /app/phase2_test.py --fallback-check" 2>&1 | tee /tmp/phase2_failover.out | grep -E '^(PASS|FAIL)'
  if grep -q "^FAIL" /tmp/phase2_failover.out || ! grep -q "^PASS" /tmp/phase2_failover.out; then
    bad "failover: fast was not served by its fallback while the primary was denied"
  else ok "failover: with the primary denied, every fast call was served by fast-fallback"; fi
  cleanup; trap - EXIT INT TERM
  sleep 20
  exec_in "python3 /app/phase2_test.py --fallback-check" 2>&1 | grep "served by the fallback  (fast-" | grep -vq "fast-fallback" \
    && ok "after removing the deny, fast is back on the primary" || info "primary not confirmed yet (IAM can take a minute; harmless)"
fi

echo; echo "== Summary: $pass passed, $warn warnings, $fail failed"
echo "      saved to $LOGFILE"
exit $(( fail > 0 ))
