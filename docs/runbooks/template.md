# Runbook: <what is broken, in the user's words>

**Alarms:** `llm-ops-<env>-<name>` (and related)
**Symptoms:** what users, callers or dashboards show
**Severity:** SEV1 / SEV2 / SEV3 (see the [index](README.md#severity-and-response))
**Owner:** team or role

## 1. Confirm and scope (≤ 5 minutes)
- Is it real? Which environment, service, tenant, model?
- Since when? What changed then (deploy, config, quota, traffic)?

```bash
# the first command to run
```

## 2. Diagnose
| Finding | Cause | Go to |
|---|---|---|
| | | |

## 3. Mitigate
Fastest safe action first (roll back, fail over, cap, disable), then the proper fix.

## 4. Verify
- Alarm back to OK; `make verify-phaseN ENV=<env>` passes; the user-facing check that proves it.

## 5. Afterwards
- Record: timeline, cause, fix, what would have caught it earlier.
- Update this runbook, add an alarm, a test or an eval case so it can't happen silently again.
