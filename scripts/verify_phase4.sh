#!/usr/bin/env bash
# Phase 4 check: RAG ingestion (S3 -> Lambda -> Titan v2 -> pgvector), mock tool APIs, the LangGraph agent on
# Fargate and the same agent on AgentCore Runtime with its tools behind AgentCore Gateway. Run from the repo
# root in Git Bash or WSL, logged in to the AWS account, after make deploy-phase-4.
#
#   scripts/verify_phase4.sh                  # everything
#   SKIP_AGENTCORE=1 scripts/verify_phase4.sh # Fargate path only
#
# Changes it makes: uploads data/kb/ to the docs bucket (idempotent: unchanged files are skipped by ETag),
# invokes the mock-tools Lambda, and creates up to two tickets in the mock tickets table (approval tests).
# Needs the Session Manager plugin (ECS Exec) and python3 with boto3 for the AgentCore test.
# Paste the whole output back for review; it holds no secrets.
set -uo pipefail

ENV="${ENV:-dev}"
mkdir -p reports
LOGFILE="reports/verify-phase4-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee "$LOGFILE") 2>&1
TF="terraform -chdir=infra/envs/$ENV"
pass=0; warn=0; fail=0
ok()   { echo "PASS  $*"; pass=$((pass+1)); }
wn()   { echo "WARN  $*"; warn=$((warn+1)); }
bad()  { echo "FAIL  $*"; fail=$((fail+1)); }
info() { echo "      $*"; }
out()  { local v; v=$($TF output -raw "$1" 2>/dev/null) || return 0; [ "$v" = "null" ] || echo "$v"; }
TMP=$(mktemp -d)

echo "== Phase 4 check: env=$ENV, $(date -u +%Y-%m-%dT%H:%MZ)"
for c in aws terraform session-manager-plugin python3; do command -v $c >/dev/null || { echo "$c not found"; exit 2; }; done
aws sts get-caller-identity >/dev/null 2>&1 || { echo "AWS CLI not logged in"; exit 2; }
AGENT_REPO=$(out agent_ecr_repository_url)
[ -n "$AGENT_REPO" ] || { echo "No agent outputs in infra/envs/$ENV: is Phase 4 deployed (enable_agent = true)?"; exit 2; }
export AWS_REGION=$(echo "$AGENT_REPO" | cut -d. -f4) AWS_DEFAULT_REGION=$(echo "$AGENT_REPO" | cut -d. -f4)
BUCKET=$(out kb_bucket); INGEST_FN=$(out ingestion_function_name); INGEST_LOGS=$(out ingestion_log_group_name)
TOOLS_PREFIX=$(out mock_tools_function_prefix); KEY_SECRET=$(out agent_key_secret_name)
# Outputs that a targeted apply did not record yet: use the names Terraform gives them, and say so.
[ -n "$TOOLS_PREFIX" ] || { TOOLS_PREFIX="mock-tools-$ENV-"; info "output mock_tools_function_prefix empty: assuming $TOOLS_PREFIX (refresh outputs: make tf-outputs ENV=$ENV)"; }
[ -n "$KEY_SECRET" ] || { KEY_SECRET="llm-$ENV/tenants/support/support-agent"; info "output agent_key_secret_name empty: assuming $KEY_SECRET (refresh outputs: make tf-outputs ENV=$ENV)"; }
CLUSTER=$(out agent_cluster_name); SERVICE=$(out agent_service_name)
RUNTIME_ARN=$(out agentcore_runtime_arn); RUNTIME_ID=$(out agentcore_runtime_id); GW_ID=$(out agentcore_gateway_id)
info "region $AWS_REGION, bucket $BUCKET, agent $CLUSTER/$SERVICE"
info "agentcore runtime ${RUNTIME_ID:-<not deployed>}, gateway ${GW_ID:-<not deployed>}"

echo; echo "== 1. Gateway prerequisites (agent alias, tenant key)"
if grep -q "model_name: agent$" gateway/config.yaml; then ok "gateway/config.yaml has the 'agent' alias"; else bad "no 'agent' alias in gateway/config.yaml"; fi
if aws secretsmanager describe-secret --secret-id "$KEY_SECRET" >/dev/null 2>&1; then ok "agent tenant key exists ($KEY_SECRET)"
else bad "tenant key $KEY_SECRET missing: run make gateway-tenants ENV=$ENV (after deploying the new gateway image)"; fi

echo; echo "== 2. Mock tool API (one Lambda per tool, direct invoke)"
aws lambda invoke --function-name "${TOOLS_PREFIX}get-customer" --cli-binary-format raw-in-base64-out \
  --payload '{"tool":"get_customer","arguments":{"customer_id":"C0001"}}' "$TMP/cust.json" >/dev/null 2>"$TMP/err" \
  && grep -q '"customer_id": "C0001"' "$TMP/cust.json" && ok "get_customer C0001 -> $(head -c 120 "$TMP/cust.json")" \
  || bad "get_customer failed: $(cat "$TMP/err" "$TMP/cust.json" 2>/dev/null | head -c 300)"
aws lambda invoke --function-name "${TOOLS_PREFIX}get-orders" --cli-binary-format raw-in-base64-out \
  --payload '{"tool":"get_orders","arguments":{"customer_id":"C0001"}}' "$TMP/orders.json" >/dev/null 2>&1 \
  && grep -q '"orders": \[{' "$TMP/orders.json" && ok "get_orders C0001 returns orders" || bad "get_orders failed: $(head -c 300 "$TMP/orders.json")"
aws lambda invoke --function-name "${TOOLS_PREFIX}get-orders" --cli-binary-format raw-in-base64-out \
  --payload '{"tool":"drop_tables"}' "$TMP/bad.json" >/dev/null 2>&1 \
  && grep -qE "unknown tool|only serves" "$TMP/bad.json" && ok "unknown tool is rejected" || bad "unknown tool not rejected: $(head -c 200 "$TMP/bad.json")"

echo; echo "== 3. RAG ingestion (S3 -> Lambda -> Titan v2 -> pgvector)"
STATE=$(aws lambda get-function-configuration --function-name "$INGEST_FN" --query '[State,LastUpdateStatus,Architectures[0],VpcConfig.VpcId]' --output text 2>&1)
case "$STATE" in Active*Successful*arm64*vpc-*) ok "ingestion Lambda active, arm64, in the VPC";; *) bad "ingestion Lambda: $STATE";; esac
NOTIF=$(aws s3api get-bucket-notification-configuration --bucket "$BUCKET" --query 'LambdaFunctionConfigurations[0].Events' --output text 2>&1)
echo "$NOTIF" | grep -q "s3:ObjectCreated" && echo "$NOTIF" | grep -q "s3:ObjectRemoved" \
  && ok "bucket notifies the Lambda on create and delete" || bad "bucket notification missing: $NOTIF"
START_MS=$(( $(date +%s) * 1000 ))
aws s3 sync data/kb "s3://$BUCKET/kb/" --exclude "*" --include "*.md" >/dev/null && info "data/kb synced to s3://$BUCKET/kb/"
# Force one fresh ingestion so this run sees a log line, even when the KB was uploaded before.
MARK="verify-phase4-$(date +%s)"
printf '# Verify marker\n\nPhase 4 verification marker %s. Ingestion writes this into pgvector.\n' "$MARK" > "$TMP/marker.md"
aws s3 cp "$TMP/marker.md" "s3://$BUCKET/verify/marker.md" >/dev/null
INGESTED=""
for i in $(seq 1 18); do
  sleep 10
  INGESTED=$(aws logs filter-log-events --log-group-name "$INGEST_LOGS" --start-time "$START_MS" \
    --filter-pattern '"verify/marker.md"' --query 'events[].message' --output text 2>/dev/null)
  echo "$INGESTED" | grep -qE '"status": "(ingested|unchanged)"' && break
done
if echo "$INGESTED" | grep -q '"status": "ingested"'; then ok "upload triggered ingestion: $(echo "$INGESTED" | grep -o '"chunks": [0-9]*' | head -1), $(echo "$INGESTED" | grep -o '"seconds": [0-9.]*' | head -1)"
else bad "no ingestion log for verify/marker.md within 3 min"; info "last ingestion errors:"
  aws logs filter-log-events --log-group-name "$INGEST_LOGS" --start-time "$START_MS" --filter-pattern '?ERROR ?Task ?Traceback' \
    --query 'events[-5:].message' --output text 2>/dev/null | cut -c1-300 | sed 's/^/      /'; fi
KB=$(aws logs filter-log-events --log-group-name "$INGEST_LOGS" --filter-pattern '"s3://'"$BUCKET"'/kb/"' \
  --query 'events[].message' --output text 2>/dev/null | grep -oE 'kb/[^"]+", "status": "(ingested|unchanged)' | sort -u | wc -l)
[ "$KB" -ge 4 ] && ok "knowledge base documents ingested ($KB log lines for kb/)" || wn "only $KB kb/ ingestion log lines found (logs kept 14 days; rerun make kb-upload after a schema reset)"
aws s3 rm "s3://$BUCKET/verify/marker.md" >/dev/null && info "marker removed (ObjectRemoved deletes its chunks)"
ERRS=$(aws logs filter-log-events --log-group-name "$INGEST_LOGS" --start-time "$START_MS" --filter-pattern '?ERROR ?Traceback' --query 'length(events)' --output text 2>/dev/null | awk '{s+=$1} END {print s+0}')
[ "${ERRS:-0}" = "0" ] && ok "no errors in ingestion logs during this run" || bad "$ERRS error lines in ingestion logs (make ingestion-logs)"

echo; echo "== 4. Agent on Fargate"
read -r DESIRED RUNNING ROLLOUT TD < <(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].[desiredCount,runningCount,deployments[0].rolloutState,taskDefinition]' --output text)
[ "$RUNNING" -ge 1 ] && [ "$RUNNING" = "$DESIRED" ] && ok "service running $RUNNING/$DESIRED ($ROLLOUT)" || bad "service running $RUNNING/$DESIRED ($ROLLOUT)"
ARCH=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.runtimePlatform.cpuArchitecture' --output text)
[ "$ARCH" = "ARM64" ] && ok "task runs on ARM64 (same image as AgentCore)" || bad "task architecture $ARCH (expected ARM64)"
TG=$(aws elbv2 describe-target-groups --query "TargetGroups[?contains(TargetGroupName, 'agent-$ENV')].TargetGroupArn | [0]" --output text 2>/dev/null)
HEALTHY=$(aws elbv2 describe-target-health --target-group-arn "$TG" --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text 2>/dev/null)
[ "${HEALTHY:-0}" -ge 1 ] && ok "$HEALTHY healthy target(s) behind the internal ALB (/ping)" || bad "no healthy ALB targets for the agent"
TASK=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$SERVICE" --query 'taskArns[0]' --output text)
echo "      running phase4_test.py inside the task (LLM calls: ~1-3 min)"
aws ecs execute-command --cluster "$CLUSTER" --task "$TASK" --container agent --interactive \
  --command "python3 /app/phase4_test.py" 2>&1 | tee "$TMP/fargate.out" | grep -vE '^(Starting|Exiting|The Session Manager plugin)'
if grep -qE "^[0-9]+ passed, 0 failed" "$TMP/fargate.out"; then ok "Fargate agent: $(grep -E '^[0-9]+ passed' "$TMP/fargate.out")"
elif grep -q "No such file" "$TMP/fargate.out"; then bad "phase4_test.py not in the running image: make deploy-phase-4"
else bad "Fargate agent: $(grep -E '^[0-9]+ passed' "$TMP/fargate.out" || echo 'test did not finish') (details above)"; fi

echo; echo "== 5. Agent on AgentCore Runtime, tools on AgentCore Gateway"
if [ "${SKIP_AGENTCORE:-0}" = "1" ] || [ -z "$RUNTIME_ARN" ]; then
  wn "AgentCore part skipped (SKIP_AGENTCORE=1 or enable_agentcore = false)"
else
  RT=$(aws bedrock-agentcore-control get-agent-runtime --agent-runtime-id "$RUNTIME_ID" \
    --query '[status,networkConfiguration.networkMode,agentRuntimeArtifact.containerConfiguration.containerUri]' --output text 2>&1)
  echo "$RT" | grep -q "^READY" && ok "runtime READY: $(echo "$RT" | tr '\t' ' ')" || bad "runtime: $RT"
  FARGATE_IMAGE=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.containerDefinitions[0].image' --output text)
  echo "$RT" | grep -q "$FARGATE_IMAGE" && ok "AgentCore runs the same image as Fargate" || wn "images differ: Fargate $FARGATE_IMAGE"
  GW=$(aws bedrock-agentcore-control get-gateway --gateway-identifier "$GW_ID" --query '[status,authorizerType,protocolType]' --output text 2>&1)
  echo "$GW" | grep -q "READY.*AWS_IAM.*MCP" && ok "gateway READY, IAM authorizer, MCP" || bad "gateway: $GW"
  TARGETS=$(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$GW_ID" --query 'items[].[name,status]' --output text 2>&1)
  [ "$(echo "$TARGETS" | grep -c READY)" -ge 5 ] && ok "5 gateway targets READY ($(echo "$TARGETS" | awk '{print $1}' | tr '\n' ' '))" || bad "gateway targets: $TARGETS"
  # Unsigned call must be refused: the gateway is not open to the internet without IAM.
  GW_URL=$(out agentcore_gateway_url)
  CODE=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$GW_URL" -H 'Content-Type: application/json' \
    -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' --max-time 20)
  case "$CODE" in 401|403) ok "unsigned MCP request refused (HTTP $CODE)";; *) bad "unsigned MCP request got HTTP $CODE (expected 401/403)";; esac
  python3 -c "import boto3" 2>/dev/null || { bad "python3 has no boto3: pip3 install boto3"; }
  echo "      running phase4_test.py against AgentCore (cold start can add ~10-30 s)"
  python3 services/agent/phase4_test.py --agentcore-arn "$RUNTIME_ARN" --region "$AWS_REGION" 2>&1 | tee "$TMP/agentcore.out"
  if grep -qE "^[0-9]+ passed, 0 failed" "$TMP/agentcore.out"; then ok "AgentCore agent: $(grep -E '^[0-9]+ passed' "$TMP/agentcore.out")"
  else bad "AgentCore agent: $(grep -E '^[0-9]+ passed' "$TMP/agentcore.out" || echo 'test did not finish') (details above; make agentcore-logs)"; fi
  LG="/aws/bedrock-agentcore/runtimes/${RUNTIME_ID}-DEFAULT"
  if ! grep -qE "^[0-9]+ passed, 0 failed" "$TMP/agentcore.out"; then
    info "runtime log groups: $(aws logs describe-log-groups --log-group-name-prefix "/aws/bedrock-agentcore/runtimes/${RUNTIME_ID}" --query 'logGroups[].logGroupName' --output text 2>&1)"
    info "last 60 runtime log lines since this run started:"
    aws logs filter-log-events --log-group-name "$LG" --start-time "$START_MS" --query 'events[-60:].message' --output text 2>&1 \
      | tr '\t' '\n' | cut -c1-300 | sed 's/^/      | /'
    info "runtime ENIs (VPC mode):"
    aws ec2 describe-network-interfaces --filters "Name=group-id,Values=$(aws bedrock-agentcore-control get-agent-runtime --agent-runtime-id "$RUNTIME_ID" \
      --query 'networkConfiguration.networkModeConfig.securityGroups[0]' --output text 2>/dev/null)" \
      --query 'NetworkInterfaces[].[AvailabilityZone,PrivateIpAddress,Status]' --output text 2>&1 | sed 's/^/      | /'
  fi
  N=$(aws logs filter-log-events --log-group-name "$LG" --start-time "$START_MS" --filter-pattern '"tools=gateway"' --query 'length(events)' --output text 2>/dev/null | awk '{s+=$1} END {print s+0}')
  [ "${N:-0}" -ge 1 ] && ok "runtime log confirms tools via the gateway (agent ready: tools=gateway)" || wn "no 'tools=gateway' line in $LG yet (logs can lag)"
fi

echo; echo "== 6. Tickets created by the approval tests"
TABLE="mock-tools-$ENV-tickets"
COUNT=$(aws dynamodb scan --table-name "$TABLE" --select COUNT --query Count --output text 2>/dev/null)
[ "${COUNT:-0}" -ge 1 ] && ok "$COUNT ticket(s) in $TABLE (only approved drafts are written)" || wn "no tickets in $TABLE"
aws dynamodb scan --table-name "$TABLE" --limit 3 --no-paginate --query 'Items[].[ticket_id.S,customer_id.S,priority.S,approved_by.S]' --output text 2>/dev/null | sed 's/^/      /'

rm -rf "$TMP"
echo; echo "== Summary: $pass passed, $warn warnings, $fail failed"
echo "      saved to $LOGFILE"
exit $(( fail > 0 ))
