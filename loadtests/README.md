# loadtests

`k6/gateway.js`: k6 load test of the LiteLLM gateway (Phase 7), run as a one-off Fargate task inside the VPC
(the gateway ALB is internal and the tasks have no internet route, so the image has the script baked in).

```bash
make loadtest-image ENV=dev                 # once (deploy-phase-7 does it): build + push loadtests/k6
make loadtest ENV=dev PROFILE=smoke         # 1 request/s for 1 minute
make loadtest ENV=dev                       # PROFILE=load: ramp to 10 requests/s, hold 5 minutes (~5,000 calls, ~$4)
make loadtest ENV=dev PROFILE=stress        # up to 30 requests/s, past the gateway's max capacity
make loadtest ENV=dev PROFILE=spike LT_MODEL=smart
```

- Arrival-rate profiles (requests per second, independent of latency), thresholds: < 2% failed, p95 under `P95_MS`
  (default 6000), > 98% checks passed.
- Traffic uses a temporary LiteLLM key with a budget cap (`MAX_BUDGET_USD`, default 10), created and deleted by
  the script with the master key from Secrets Manager. It shows up as its own key in the cost dashboard.
- `scripts/run_loadtest.sh` records the gateway's desired/running tasks every 30 s, so the report
  (`reports/loadtest-<ts>.md`) shows whether autoscaling (ALB requests per task: 300/min, CPU 60%) kept up.
- Every call pays the model and two guardrail checks: run `load`/`stress` deliberately, not on every change.
