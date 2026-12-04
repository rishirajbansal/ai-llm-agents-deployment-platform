#!/usr/bin/env bash
# Phase 6 check: per-request cost logging in the gateway and the per-tenant cost dashboard.
# Run from the repo root in Git Bash or WSL, logged in to the AWS account, after make deploy-phase-6.
#
#   scripts/verify_phase6.sh
#
# 1. dashboard, metric filters and tenant alarms exist
# 2. in-task test (gateway/phase6_test.py): every deployment has a price; 2 tenants x 2 small calls with temporary
#    keys (deleted afterwards) are answered and charged
# 3. those calls show up as llm_cost lines in CloudWatch Logs with tenant, tokens, model and guardrail cost
# 4. the cost metrics exist per tenant (metric filters publish within a few minutes)
# The benchmark is separate (make cost-benchmark): it takes ~10-20 minutes and needs the GPU tier running.
# Needs the Session Manager plugin for ECS Exec. Paste the whole output back for review; it holds no secrets.
set -uo pipefail

ENV="${ENV:-dev}"
mkdir -p reports
LOGFILE="reports/verify-phase6-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee "$LOGFILE") 2>&1
TF="terraform -chdir=infra/envs/$ENV"
pass=0; warn=0; fail=0
ok()   { echo "PASS  $*"; pass=$((pass+1)); }
wn()   { echo "WARN  $*"; warn=$((warn+1)); }
bad()  { echo "FAIL  $*"; fail=$((fail+1)); }
info() { echo "      $*"; }
out()  { local v; v=$($TF output -raw "$1" 2>/dev/null) || return 0; [ "$v" = "null" ] || echo "$v"; }

echo "== Phase 6 check: env=$ENV, $(date -u +%Y-%m-%dT%H:%MZ)"
for c in aws terraform session-manager-plugin python3; do command -v $c >/dev/null || { echo "$c not found"; exit 2; }; done
aws sts get-caller-identity >/dev/null 2>&1 || { echo "AWS CLI not logged in"; exit 2; }
GW_REPO=$(out gateway_ecr_repository_url)
[ -n "$GW_REPO" ] || { echo "No gateway outputs in infra/envs/$ENV: is Phase 2 deployed? (make tf-outputs)"; exit 2; }
export AWS_REGION=$(echo "$GW_REPO" | cut -d. -f4) AWS_DEFAULT_REGION=$(echo "$GW_REPO" | cut -d. -f4)
CLUSTER=$(out gateway_cluster_name); SERVICE=$(out gateway_service_name); LG=$(out gateway_log_group_name)
DASH=$(out cost_dashboard_name); NS=$(out cost_metrics_namespace); URL=$(out cost_dashboard_url)
info "gateway $CLUSTER/$SERVICE, logs $LG"

echo; echo "== 1. Dashboard, metric filters, alarms"
if [ -z "$DASH" ]; then bad "no cost_dashboard_name output: run make deploy-phase-6 ENV=$ENV"; DASH="llm-cost-$ENV"; NS="LLMPlatform/Cost"; fi
aws cloudwatch get-dashboard --dashboard-name "$DASH" >/dev/null 2>&1 && ok "dashboard $DASH exists" || bad "dashboard $DASH missing"
NF=$(aws logs describe-metric-filters --log-group-name "$LG" --filter-name-prefix "$DASH-" --query 'length(metricFilters)' --output text 2>/dev/null)
[ "${NF:-0}" -ge 24 ] 2>/dev/null && ok "$NF metric filters on the gateway log group (8 measures x tenant / model / total)" \
  || bad "expected 24 metric filters with prefix $DASH- on $LG, found ${NF:-0}"
ALARMS=$(aws cloudwatch describe-alarms --alarm-name-prefix "$DASH-" --query 'MetricAlarms[].AlarmName' --output text 2>/dev/null)
[ -n "$ALARMS" ] && ok "tenant daily cost alarms: $(echo $ALARMS | wc -w)" || wn "no tenant cost alarms (tenants without a 30d max_budget get none)"
for a in $ALARMS; do info "$a"; done

echo; echo "== 2. In-task test (phase6_test.py): prices and charged calls per tenant"
TASK=$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$SERVICE" --query 'taskArns[0]' --output text)
aws ecs execute-command --cluster "$CLUSTER" --task "$TASK" --container litellm --interactive \
  --command "python3 /app/phase6_test.py" 2>&1 | tr -d '\r' | tee /tmp/phase6_test.out | grep -vE '^(Starting|Exiting|The Session Manager plugin)'
if grep -q "No such file" /tmp/phase6_test.out; then bad "phase6_test.py not in the running image: run make deploy-phase-6 ENV=$ENV"
elif grep -q " 0 failed" /tmp/phase6_test.out; then ok "in-task test passed"
else bad "in-task test has failures (see above)"; fi
STAMP=$(sed -n 's/^P6_CALLS //p' /tmp/phase6_test.out | python3 -c "import json,sys; print(json.load(sys.stdin)['stamp'])" 2>/dev/null)

echo; echo "== 3. llm_cost lines in CloudWatch Logs"
if [ -z "$STAMP" ]; then
  bad "no P6_CALLS line from the in-task test: cannot look up its log lines"
else
  QUERY="fields tenant, key_alias, model_group, deployment, prompt_tokens, completion_tokens, model_cost_usd, guardrail_text_units, total_cost_usd, latency_ms | filter event = 'llm_cost' and key_alias like /p6test-$STAMP/"
  ROWS=""
  for i in 1 2 3 4 5 6; do
    sleep 15
    QID=$(aws logs start-query --log-group-name "$LG" --start-time $(( $(date +%s) - 1800 )) --end-time $(( $(date +%s) + 60 )) \
      --query-string "$QUERY" --query queryId --output text 2>/dev/null)
    for j in 1 2 3 4 5 6 7 8 9 10; do
      R=$(aws logs get-query-results --query-id "$QID" --output json 2>/dev/null)
      echo "$R" | grep -q '"status": "Complete"' && break; sleep 2
    done
    ROWS=$(echo "$R" | python3 -c "
import json, sys
r = json.load(sys.stdin).get('results', [])
for row in r:
    d = {c['field']: c['value'] for c in row}
    print('\t'.join(d.get(k, '-') for k in ('tenant', 'key_alias', 'model_group', 'deployment', 'prompt_tokens', 'completion_tokens', 'model_cost_usd', 'guardrail_text_units', 'total_cost_usd', 'latency_ms')))
" 2>/dev/null)
    [ "$(echo "$ROWS" | grep -c .)" -ge 4 ] && break
  done
  N=$(echo "$ROWS" | grep -c .)
  info "tenant  key  model  deployment  in  out  model\$  guardrail-units  total\$  latency-ms"
  echo "$ROWS" | sed 's/^/      | /'
  [ "$N" -ge 4 ] && ok "$N llm_cost lines for the test calls" || bad "expected 4 llm_cost lines for key *-p6test-$STAMP, found $N (is cost_logger in config.yaml callbacks and the image rebuilt?)"
  for t in acme globex; do
    echo "$ROWS" | awk -F'\t' -v t=$t '$1==t' | grep -q . && ok "tenant $t attributed" || bad "no llm_cost line with tenant $t"
  done
  echo "$ROWS" | awk -F'\t' '$9+0 > 0 && $8+0 > 0 && $5+0 > 0' | grep -q . && ok "lines carry tokens, guardrail units and a total cost > 0" \
    || bad "llm_cost lines without tokens / guardrail units / cost"
fi

echo; echo "== 4. Cost metrics per tenant"
METRICS=$(aws cloudwatch list-metrics --namespace "$NS" --metric-name CostUSD --query 'Metrics[].Dimensions[?Name==`Tenant`].Value[]' --output text 2>/dev/null)
info "tenants with a CostUSD metric: ${METRICS:-none yet}"
for t in acme globex; do
  echo "$METRICS" | tr '\t' '\n' | grep -qx "$t" && ok "metric $NS/CostUSD{Tenant=$t} exists" \
    || wn "no $NS/CostUSD{Tenant=$t} yet (metric filters can take a few minutes; run again)"
done

echo; echo "== 5. Benchmark"
LATEST=$(ls -t reports/benchmark-*.md 2>/dev/null | head -1)
[ -n "$LATEST" ] && info "latest cost benchmark: $LATEST" || info "no benchmark yet: make cost-benchmark ENV=$ENV (gpu-on first to include vLLM)"

echo; echo "== Summary: $pass passed, $warn warnings, $fail failed"
[ -n "$URL" ] && echo "      dashboard: $URL"
echo "      saved to $LOGFILE"
exit $(( fail > 0 ))
