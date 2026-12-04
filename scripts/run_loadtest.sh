#!/usr/bin/env bash
# k6 load test of the LiteLLM gateway, run as a one-off Fargate task inside the VPC (loadtests/k6/gateway.js).
#
#   scripts/run_loadtest.sh                    # PROFILE=load: ramp to 10 requests/s, hold 5 min (~11 min, ~5k calls, ~$4)
#   PROFILE=smoke scripts/run_loadtest.sh      # 1 request/s for 1 min (~60 calls)
#   PROFILE=stress scripts/run_loadtest.sh     # to 30 requests/s: past the gateway's max capacity
#   PROFILE=spike  scripts/run_loadtest.sh     # 2 -> 25 requests/s in 20 s
#   MODEL=smart P95_MS=8000 MAX_BUDGET_USD=5 scripts/run_loadtest.sh
#
# While k6 runs, this records the gateway's desired/running task count every 30 s, so the report shows whether
# and when autoscaling added capacity. Output: reports/loadtest-<ts>.md / .json / .log
# Changes it makes: one k6 task (stops by itself) and a temporary LiteLLM key with a budget cap (deleted by k6).
set -uo pipefail

ENV="${ENV:-dev}"; PROFILE="${PROFILE:-load}"; MODEL="${MODEL:-fast}"; P95_MS="${P95_MS:-6000}"; MAX_BUDGET_USD="${MAX_BUDGET_USD:-10}"
mkdir -p reports
TS=$(date +%Y%m%d-%H%M%S)
BASE="reports/loadtest-$TS"
exec > >(tee "$BASE.log") 2>&1
TF="terraform -chdir=infra/envs/$ENV"

for c in aws terraform python3; do command -v $c >/dev/null || { echo "$c not found"; exit 2; }; done
LT=$($TF output -json loadtest 2>/dev/null)
[ -n "$LT" ] && [ "$LT" != "null" ] || { echo "no loadtest output: run make deploy-phase-7 ENV=$ENV"; exit 2; }
get() { echo "$LT" | python3 -c "import json,sys; v=json.load(sys.stdin)['$1']; print(','.join(v) if isinstance(v, list) else v)"; }
CLUSTER=$(get cluster); FAMILY=$(get task_family); SUBNETS=$(get subnets); SG=$(get security_group_id)
LOGS=$(get log_group); TARGET=$(get target_url); SERVICE=$(get service)
export AWS_REGION=$(echo "$(get repository_url)" | cut -d. -f4) AWS_DEFAULT_REGION=$(echo "$(get repository_url)" | cut -d. -f4)

echo "== k6 load test: env=$ENV profile=$PROFILE model=$MODEL p95<${P95_MS}ms budget \$$MAX_BUDGET_USD, $(date -u +%Y-%m-%dT%H:%MZ)"
echo "      target $TARGET ($CLUSTER/$SERVICE)"
OVERRIDES=$(python3 -c "
import json
env = {'TARGET_URL': '$TARGET', 'PROFILE': '$PROFILE', 'MODEL': '$MODEL', 'P95_MS': '$P95_MS', 'MAX_BUDGET_USD': '$MAX_BUDGET_USD'}
print(json.dumps({'containerOverrides': [{'name': 'k6', 'environment': [{'name': k, 'value': v} for k, v in env.items()]}]}))")
TASK=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "$FAMILY" --launch-type FARGATE --count 1 \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=DISABLED}" \
  --overrides "$OVERRIDES" --query 'tasks[0].taskArn' --output text) || exit 2
[ -n "$TASK" ] && [ "$TASK" != "None" ] || { echo "run-task returned no task (image pushed? make loadtest-image)"; exit 2; }
TASK_ID=${TASK##*/}
START_EPOCH=$(date -u +%s)
echo "      k6 task $TASK_ID"

echo; echo "time (UTC)  k6        gateway desired/running"
TIMELINE="$BASE.timeline"; : > "$TIMELINE"
for _ in $(seq 1 90); do  # up to 45 min
  K6=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK" --query 'tasks[0].lastStatus' --output text)
  read -r DESIRED RUNNING < <(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
    --query 'services[0].[desiredCount,runningCount]' --output text)
  NOW=$(date -u +%H:%M:%S)
  printf "%s    %-9s %s/%s\n" "$NOW" "$K6" "$DESIRED" "$RUNNING"
  echo "$NOW $K6 $DESIRED $RUNNING" >> "$TIMELINE"
  [ "$K6" = "STOPPED" ] && break
  sleep 30
done
EXIT_CODE=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK" --query 'tasks[0].containers[0].exitCode' --output text)
REASON=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK" --query 'tasks[0].stoppedReason' --output text)
sleep 10  # let the last log lines arrive
aws logs get-log-events --log-group-name "$LOGS" --log-stream-name "k6/k6/$TASK_ID" --start-from-head \
  --query 'events[].message' --output text 2>/dev/null | tr '\t' '\n' > "$BASE.k6.txt"

# Why calls failed, from the gateway's side: k6 only sees "429" or "timeout"; the gateway logs say whether that was
# Bedrock throttling the model, the guardrail (ApplyGuardrail has its own quota), a key/team limit or a slow model.
GW_LOGS=$($TF output -raw gateway_log_group_name 2>/dev/null)
END_EPOCH=$(( $(date -u +%s) + 60 ))
insights() {  # insights <query> <out file>: one Logs Insights query over the test window, rows as TSV
  local qid status
  qid=$(aws logs start-query --log-group-name "$GW_LOGS" --start-time "$START_EPOCH" --end-time "$END_EPOCH" \
    --query-string "$1" --query queryId --output text 2>/dev/null) || return 1
  for _ in $(seq 1 30); do
    status=$(aws logs get-query-results --query-id "$qid" --query status --output text 2>/dev/null)
    [ "$status" = "Complete" ] && break; sleep 2
  done
  aws logs get-query-results --query-id "$qid" --output json 2>/dev/null > "$2"
}
if [ -n "$GW_LOGS" ]; then
  echo; echo "      reading gateway logs ($GW_LOGS) for the test window"
  insights 'filter event = "llm_cost" and key_alias like /^loadtest-/
    | stats count(*) as calls, sum(error_n) as errors, round(avg(latency_ms)) as avg_ms, round(pct(latency_ms, 95)) as p95_ms
      by model_group, deployment, status, error_type | sort calls desc' "$BASE.gw-calls.json"
  insights 'filter @message like /(?i)throttl|too many requests|rate ?limit|429|quota|timeout|timed out/
    | fields substr(@message, 0, 180) as sample
    | stats count(*) as n by sample | sort n desc | limit 10' "$BASE.gw-errors.json"
fi

python3 - "$BASE" "$EXIT_CODE" "$REASON" "$TIMELINE" <<'PY'
import json, sys
base, exit_code, reason, timeline = sys.argv[1:5]
lines = open(f"{base}.k6.txt").read().splitlines()
summary = next((json.loads(l.split("K6_SUMMARY ", 1)[1]) for l in lines if "K6_SUMMARY " in l), None)
tl = [l.split() for l in open(timeline).read().splitlines() if l.strip()]
report = {"exit_code": exit_code, "stopped_reason": reason, "summary": summary,
          "timeline": [{"time": t[0], "k6": t[1], "desired": t[2], "running": t[3]} for t in tl]}
json.dump(report, open(f"{base}.json", "w"), indent=1)
out = [f"# Load test: {summary['profile'] if summary else '?'} on the gateway", ""]
if not summary:
    out += [f"No K6_SUMMARY line in the k6 log (exit code {exit_code}, {reason}). Last lines:", "", "```", *lines[-20:], "```"]
else:
    s, l = summary, summary["latency_ms"]
    fmt = lambda x, d=0: "-" if x is None else f"{x:,.{d}f}"
    out += [f"Model `{s['model']}`, {fmt(s['requests'])} requests at {fmt(s['requests_per_s'], 1)}/s, target {s['target']}.", "",
            f"**{'PASS' if s['passed'] else 'FAIL'}** (k6 exit code {exit_code})", "",
            "| Metric | Value |", "|---|---|",
            f"| Latency p50 / p95 / p99 / max (ms) | {fmt(l['p50'])} / {fmt(l['p95'])} / {fmt(l['p99'])} / {fmt(l['max'])} |",
            f"| Failed requests | {fmt((s['failed_rate'] or 0) * 100, 2)}% |",
            f"| 429 throttled / 5xx / guardrail blocks / budget exceeded | {s['throttled_429']} / {s['server_errors_5xx']} / {s['guardrail_blocked']} / {s['budget_exceeded']} |",
            f"| Dropped iterations (k6 couldn't keep the rate) | {s['dropped_iterations']} |",
            f"| Tokens in / out | {fmt(s['prompt_tokens'])} / {fmt(s['completion_tokens'])} |", "",
            "| Threshold | OK |", "|---|---|"] + [f"| `{k}` | {'yes' if v else '**no**'} |" for k, v in s["thresholds"].items()]
def rows(path):
    try:
        res = json.load(open(path)).get("results") or []
    except (OSError, ValueError):
        return None
    return [{c["field"]: c["value"] for c in r} for r in res]
calls, errors = rows(f"{base}.gw-calls.json"), rows(f"{base}.gw-errors.json")
if calls is not None or errors is not None:
    out += ["", "## What the gateway saw", "",
            "Calls made with the load test key, by model deployment and outcome (from the gateway's llm_cost log lines).", ""]
    if calls:
        cols = ["model_group", "deployment", "status", "error_type", "calls", "avg_ms", "p95_ms"]
        out += ["| " + " | ".join(cols) + " |", "|" + "---|" * len(cols)]
        out += ["| " + " | ".join(r.get(c, "") or "" for c in cols) + " |" for r in calls]
    else:
        out += ["No llm_cost lines for the load test key in the window."]
    out += ["", "Most frequent throttling / rate-limit / timeout log lines:", ""]
    out += ([f"- {r.get('n')} x `{r.get('sample', '')[:180]}`" for r in errors] if errors else ["- none"])
    out += ["", "Reading it: `RateLimitError` on the model deployment = Bedrock on-demand quota for that model; on the "
            "guardrail = ApplyGuardrail text units/s quota; a k6 timeout with no gateway error = the call was still "
            "retrying when k6 gave up after 60 s (see docs/runbooks/llm-errors.md and latency-and-capacity.md)."]
desired = [int(t[2]) for t in tl if t[2].isdigit()]
out += ["", "## Gateway autoscaling during the test", "",
        f"Tasks: started at {desired[0] if desired else '?'}, peaked at {max(desired) if desired else '?'}.", "",
        "| Time (UTC) | k6 | Desired | Running |", "|---|---|---|---|"] + [f"| {t[0]} | {t[1]} | {t[2]} | {t[3]} |" for t in tl]
open(f"{base}.md", "w").write("\n".join(out) + "\n")
print("\n" + "\n".join(out))
PY
echo; echo "      saved to $BASE.md / .json / .log"
[ "$EXIT_CODE" = "0" ]
