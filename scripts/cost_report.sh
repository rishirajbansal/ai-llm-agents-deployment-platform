#!/usr/bin/env bash
# Cost per tenant and per tenant + model from the gateway's llm_cost log lines (gateway/cost_logger.py).
#
#   scripts/cost_report.sh              # last 30 days
#   DAYS=7 scripts/cost_report.sh
#
# Same numbers as the cost dashboard tables, printed and saved to reports/cost-report-<ts>.md.
# Model cost uses the prices in gateway/config.yaml (model_info); guardrail cost is estimated per text unit.
# Compare with Cost Explorer for the billed amount.
set -uo pipefail

ENV="${ENV:-dev}"; DAYS="${DAYS:-30}"
TF="terraform -chdir=infra/envs/$ENV"
LG=$($TF output -raw gateway_log_group_name 2>/dev/null)
[ -n "$LG" ] || { echo "no gateway_log_group_name output in infra/envs/$ENV (make tf-outputs)"; exit 2; }
mkdir -p reports
OUTFILE="reports/cost-report-$(date +%Y%m%d-%H%M%S).md"
END=$(date +%s); START=$(( END - DAYS * 86400 ))

run_query() {  # $1 = query; prints the result rows as a markdown table
  local qid r
  qid=$(aws logs start-query --log-group-name "$LG" --start-time "$START" --end-time "$END" --query-string "$1" --query queryId --output text) || return 1
  for _ in $(seq 1 60); do
    r=$(aws logs get-query-results --query-id "$qid" --output json)
    echo "$r" | grep -q '"status": "\(Complete\|Failed\|Cancelled\|Timeout\)"' && break
    sleep 2
  done
  echo "$r" | python3 -c '
import json, sys
rows = [{c["field"]: c["value"] for c in row if not c["field"].startswith("@")} for row in json.load(sys.stdin).get("results", [])]
if not rows:
    print("_no llm_cost lines in this period_"); sys.exit()
cols = list(rows[0])
def cell(v):
    try:
        f = float(v)
        return f"{f:,.4f}" if abs(f) < 100 and f != int(f) else f"{f:,.0f}"
    except ValueError:
        return v
print("| " + " | ".join(cols) + " |"); print("|" + "---|" * len(cols))
for r in rows:
    print("| " + " | ".join(cell(r.get(c, "")) for c in cols) + " |")
'
}

STATS='count(*) as requests, sum(prompt_tokens) as input_tokens, sum(completion_tokens) as output_tokens, sum(model_cost_usd) as model_usd, sum(guardrail_cost_usd) as guardrail_usd, sum(total_cost_usd) as total_usd, 1000 * avg(total_cost_usd) as usd_per_1k_requests'
{
  echo "# LLM cost report ($ENV, last $DAYS days)"
  echo
  echo "From \`llm_cost\` lines in \`$LG\`, $(date -u -d "@$START" +%Y-%m-%d 2>/dev/null || date -u -r "$START" +%Y-%m-%d) to $(date -u +%Y-%m-%d)."
  echo
  echo "## Per tenant"
  echo
  run_query "filter event = 'llm_cost' | stats $STATS by tenant | sort total_usd desc"
  echo
  echo "## Per tenant and model"
  echo
  run_query "filter event = 'llm_cost' | stats $STATS by tenant, model_group | sort total_usd desc"
  echo
  echo "## Total"
  echo
  run_query "filter event = 'llm_cost' | stats $STATS"
} | tee "$OUTFILE"
echo
echo "saved to $OUTFILE"
