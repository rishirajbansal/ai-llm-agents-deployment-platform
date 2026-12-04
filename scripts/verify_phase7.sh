#!/usr/bin/env bash
# Phase 7 check: traces end to end, dashboards and alarms, load test runner, eval and load test results.
# Run from the repo root in Git Bash or WSL, logged in to the AWS account, after make deploy-phase-7.
#
#   scripts/verify_phase7.sh
#
# 1. tracing set up: xray endpoint, collector sidecar in the API, gateway and agent tasks, running
# 2. a real request through the front door (temporary Cognito user): /v1/chat (API) and an agent turn that needs a
#    tool, then their X-Ray traces must contain the API / the agent, the gateway and the tool Lambda
# 3. ops dashboard, alarms (none firing), SNS topic; cost dashboard link
# 4. load test runner (task definition, image) and the latest eval / load test reports
# Changes it makes, undone before it exits: a temporary Cognito user. Two model calls and one tool call.
set -uo pipefail

ENV="${ENV:-dev}"
mkdir -p reports
LOGFILE="reports/verify-phase7-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee "$LOGFILE") 2>&1
TF="terraform -chdir=infra/envs/$ENV"
pass=0; warn=0; fail=0
ok()   { echo "PASS  $*"; pass=$((pass+1)); }
wn()   { echo "WARN  $*"; warn=$((warn+1)); }
bad()  { echo "FAIL  $*"; fail=$((fail+1)); }
info() { echo "      $*"; }
out()  { local v; v=$($TF output -raw "$1" 2>/dev/null) || return 0; [ "$v" = "null" ] || echo "$v"; }

echo "== Phase 7 check: env=$ENV, $(date -u +%Y-%m-%dT%H:%MZ)"
for c in aws terraform python3; do command -v $c >/dev/null || { echo "$c not found"; exit 2; }; done
aws sts get-caller-identity >/dev/null 2>&1 || { echo "AWS CLI not logged in"; exit 2; }
POOL=$(out cognito_user_pool_id); [ -n "$POOL" ] || { echo "no Phase 5 outputs: make tf-outputs ENV=$ENV"; exit 2; }
export AWS_REGION=$(echo "$POOL" | cut -d_ -f1) AWS_DEFAULT_REGION=$(echo "$POOL" | cut -d_ -f1)
API=$(out api_url); CLIENT=$(out cognito_client_id)

echo; echo "== 1. Tracing set up"
[ "$(out tracing_enabled)" = "true" ] && ok "tracing enabled (collector image $(out otel_collector_repository_url))" \
  || bad "tracing_enabled is not true: run make otel-image ENV=$ENV, then make deploy-phase-7"
XRAY=$(aws ec2 describe-vpc-endpoints --filters Name=service-name,Values=com.amazonaws.$AWS_REGION.xray --query 'VpcEndpoints[0].State' --output text)
[ "$XRAY" = "available" ] && ok "xray VPC endpoint available" || bad "xray VPC endpoint: ${XRAY:-missing}"
for svc in "$(out cluster_name)|$(out service_name)" "$(out gateway_cluster_name)|$(out gateway_service_name)" "$(out agent_cluster_name)|$(out agent_service_name)"; do
  CL=${svc%%|*}; SV=${svc##*|}; [ -n "$CL" ] || continue
  TASK=$(aws ecs list-tasks --cluster "$CL" --service-name "$SV" --query 'taskArns[0]' --output text)
  ST=$(aws ecs describe-tasks --cluster "$CL" --tasks "$TASK" --query 'tasks[0].containers[?name==`otel-collector`].lastStatus' --output text 2>/dev/null)
  [ "$ST" = "RUNNING" ] && ok "$SV: otel-collector sidecar running" || bad "$SV: otel-collector sidecar ${ST:-not in the task} (redeploy the service)"
done

echo; echo "== 2. A traced request end to end"
TS=$(date +%Y%m%d%H%M%S); USER_EMAIL="verify7-$TS@example.com"
PASS="Vp!$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')3c"
cleanup() { aws cognito-idp admin-delete-user --user-pool-id "$POOL" --username "$USER_EMAIL" 2>/dev/null && echo "      temporary user deleted"; }
trap cleanup EXIT INT TERM
aws cognito-idp admin-create-user --user-pool-id "$POOL" --username "$USER_EMAIL" --message-action SUPPRESS \
  --user-attributes Name=email,Value="$USER_EMAIL" Name=email_verified,Value=true >/dev/null \
  && aws cognito-idp admin-set-user-password --user-pool-id "$POOL" --username "$USER_EMAIL" --password "$PASS" --permanent \
  && aws cognito-idp admin-add-user-to-group --user-pool-id "$POOL" --username "$USER_EMAIL" --group-name agents
TOKEN=$(aws cognito-idp admin-initiate-auth --user-pool-id "$POOL" --client-id "$CLIENT" --auth-flow ADMIN_USER_PASSWORD_AUTH \
  --auth-parameters USERNAME="$USER_EMAIL",PASSWORD="$PASS" --query AuthenticationResult.IdToken --output text)
post() {  # $1 = path, $2 = JSON body; prints "<http status> <body>"
  python3 - "$API$1" "$TOKEN" "$2" <<'PY'
import json, sys, urllib.request, urllib.error
url, token, body = sys.argv[1:4]
req = urllib.request.Request(url, data=body.encode(), method="POST",
                             headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
try:
    with urllib.request.urlopen(req, timeout=60) as r:
        print(r.status, r.read().decode())
except urllib.error.HTTPError as e:
    print(e.code, e.read().decode()[:300])
except Exception as e:
    print(0, json.dumps({"error": str(e)}))
PY
}
field() { python3 -c "import json,sys; d=json.loads(sys.argv[1]); print(d.get('$2') or '')" "$1" 2>/dev/null; }

R=$(post /v1/chat '{"messages":[{"role":"user","content":"Name one Wi-Fi band in one word."}],"max_tokens":20}')
CODE=${R%% *}; BODY=${R#* }; API_TRACE=$(field "$BODY" trace_id)
[ "$CODE" = "200" ] && ok "API /v1/chat answered (trace $API_TRACE)" || bad "API /v1/chat: HTTP $CODE ${BODY:0:160}"
R=$(post /agent/invocations '{"prompt":"What support plan is customer C0003 on?"}')
CODE=${R%% *}; BODY=${R#* }; AGENT_TRACE=$(field "$BODY" trace_id); STATUS=$(field "$BODY" status)
info "agent: HTTP $CODE, status $STATUS, tools $(field "$BODY" tools_used)"
[ "$CODE" = "200" ] && [ -n "$AGENT_TRACE" ] && ok "agent turn answered with trace $AGENT_TRACE" \
  || bad "agent turn: HTTP $CODE ${BODY:0:160} (no trace_id: is the new agent image deployed?)"
[ "$STATUS" = "blocked" ] && wn "the guardrail blocked the turn: no tool call to trace (docs/runbooks/guardrail-blocks.md)"

segments() {  # $1 = trace id; prints the segment names in the trace
  python3 - "$1" <<'PY'
import json, subprocess, sys
r = subprocess.run(["aws", "xray", "batch-get-traces", "--trace-ids", sys.argv[1], "--output", "json"], capture_output=True, text=True)
names = set()
for t in json.loads(r.stdout or "{}").get("Traces", []):
    for s in t.get("Segments", []):
        doc = json.loads(s["Document"])
        names.add(doc.get("name", "?"))
        for sub in doc.get("subsegments", []):
            if sub.get("namespace") == "remote" or sub.get("name", "").startswith(("lambda", "Lambda")):
                names.add("-> " + sub.get("name", "?"))
print("\n".join(sorted(names)))
PY
}
if [ -n "$AGENT_TRACE$API_TRACE" ]; then
  info "waiting 45 s for X-Ray to index the traces"; sleep 45
fi
if [ -n "$API_TRACE" ]; then
  S=$(segments "$API_TRACE"); info "API trace segments: $(echo $S)"
  echo "$S" | grep -q "llm-api-$ENV" && ok "API trace in X-Ray (llm-api-$ENV)" || bad "API trace $API_TRACE not in X-Ray (collector logs: aws logs tail /ecs/llm-api-$ENV --log-stream-name-prefix otel)"
fi
if [ -n "$AGENT_TRACE" ]; then
  S=$(segments "$AGENT_TRACE"); info "agent trace segments: $(echo $S)"
  echo "$S" | grep -q "agent-$ENV" && ok "agent span in the trace" || bad "no agent-$ENV segment in trace $AGENT_TRACE"
  if echo "$S" | grep -q "llm-gw-$ENV"; then ok "gateway span joined the agent's trace (traceparent)"
  else
    bad "no llm-gw-$ENV segment in the agent's trace"
    # Diagnose: does the gateway send spans at all, and what do LiteLLM and its collector say?
    SINCE=$(( $(date +%s) - 1800 )); SINCE_MS=$(( SINCE * 1000 ))
    N=$(aws xray get-trace-summaries --start-time "$SINCE" --end-time "$(date +%s)" \
      --filter-expression "service(\"llm-gw-$ENV\")" --query 'length(TraceSummaries)' --output text 2>/dev/null)
    info "llm-gw-$ENV traces of any kind in X-Ray (30 min): ${N:-?} (0 = no spans arrive; >0 = spans arrive but in their own traces)"
    info "gateway log lines about OpenTelemetry:"
    aws logs filter-log-events --log-group-name "/ecs/llm-gw-$ENV" --start-time "$SINCE_MS" \
      --filter-pattern '?otel ?OTEL ?opentelemetry ?OpenTelemetry ?traceparent' --query 'events[-6:].message' --output text 2>/dev/null \
      | tr '\t' '\n' | cut -c1-220 | sed 's/^/      | /'
    info "gateway collector warnings/errors:"
    aws logs filter-log-events --log-group-name "/ecs/llm-gw-$ENV" --log-stream-name-prefix otel --start-time "$SINCE_MS" \
      --filter-pattern '?error ?warn ?invalid ?dropped' --query 'events[-6:].message' --output text 2>/dev/null \
      | tr '\t' '\n' | cut -c1-220 | sed 's/^/      | /'
  fi
  if [ "$STATUS" != "blocked" ]; then
    echo "$S" | grep -q "get-customer" && ok "tool Lambda joined the trace (get-customer)" || wn "no get-customer Lambda segment yet (Lambda segments can lag a minute; run again)"
  fi
fi
info "X-Ray: $(out xray_traces_url)"

echo; echo "== 3. Dashboards and alarms"
OPS=$(out ops_dashboard_name)
aws cloudwatch get-dashboard --dashboard-name "$OPS" >/dev/null 2>&1 && ok "ops dashboard $OPS exists" || bad "ops dashboard ${OPS:-?} missing"
ALARMS=$(aws cloudwatch describe-alarms --alarm-name-prefix "llm-ops-$ENV-" --query 'MetricAlarms[].[AlarmName,StateValue]' --output text)
N=$(echo "$ALARMS" | grep -c .)
[ "$N" -ge 12 ] && ok "$N ops alarms" || bad "expected at least 12 ops alarms, found $N"
FIRING=$(echo "$ALARMS" | awk '$2=="ALARM"{print $1}')
[ -z "$FIRING" ] && ok "no ops alarm firing" || { wn "alarms firing: $(echo $FIRING)"; info "see the runbook named in each alarm's description"; }
echo "$ALARMS" | awk '{printf "      %-55s %s\n", $1, $2}'
TOPIC=$(out alarm_topic_arn)
SUBS=$(aws sns list-subscriptions-by-topic --topic-arn "$TOPIC" --query 'Subscriptions[].[Protocol,SubscriptionArn]' --output text 2>/dev/null)
[ -n "$SUBS" ] && info "alarm topic subscriptions: $(echo $SUBS | sed 's/arn:[^ ]*/confirmed/g')" \
  || wn "no subscription on the alarm topic: set alarm_email in terraform.tfvars (or subscribe your own endpoint)"
info "ops dashboard: $(out ops_dashboard_url)"

echo; echo "== 4. Load test runner and latest results"
LT_REPO=$($TF output -json loadtest 2>/dev/null | python3 -c "import json,sys; print(json.load(sys.stdin)['repository_url'])" 2>/dev/null)
TAGS=$(aws ecr list-images --repository-name "${LT_REPO##*/}" --query 'length(imageIds)' --output text 2>/dev/null)
[ "${TAGS:-0}" -ge 1 ] 2>/dev/null && ok "k6 image pushed (${LT_REPO##*/})" || wn "no k6 image yet: make loadtest-image ENV=$ENV"
L=$(ls -t reports/loadtest-*.md 2>/dev/null | head -1); E=$(ls -t reports/eval-*.md 2>/dev/null | head -1)
[ -n "$L" ] && info "latest load test: $L ($(grep -m1 -oE 'PASS|FAIL' "$L"))" || info "no load test yet: make loadtest ENV=$ENV PROFILE=smoke"
[ -n "$E" ] && info "latest evals: $E ($(head -1 "$E" | sed 's/# //'))" || info "no eval run yet: make evals ENV=$ENV"

echo; echo "== Summary: $pass passed, $warn warnings, $fail failed"
echo "      saved to $LOGFILE"
exit $(( fail > 0 ))
