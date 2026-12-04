# Runbook: prompt-injection alert (suspected attack on the agent)

**Alarms:** `llm-ops-<env>-guardrail-blocks` (> 10 blocked agent turns in 15 minutes); a red-team case failing in
the release gate; GuardDuty or WAF findings; a user reporting odd agent behaviour.
**Severity:** SEV2 while investigating; **SEV1** if data left the platform or a ticket was created without
approval.
**Owner:** platform on call + security contact.

A spike of blocks means the guardrail is working, but someone may be probing. The job is to find out **who**,
**whether anything got through**, and to **stop it**, in that order.

```mermaid
flowchart LR
    T["1. Triage<br/>attack or false positive?"] --> C["2. Contain<br/>user, key, IP, document"]
    C --> I["3. Impact<br/>what got through?"]
    I --> E["4. Eradicate<br/>remove poisoned data, fix the gap"]
    E --> R["5. Recover + report"]
```

## 1. Triage: attack or false positive? (5 minutes)

Agent logs (`make agent-logs ENV=<env>`) or Logs Insights on the agent log group:

```text
filter status = "blocked"
| stats count(*) as blocked by caller, bin(5m)
| sort blocked desc
```

| Pattern | Verdict |
|---|---|
| Many blocks from **one** `caller` (Cognito `sub`) / `thread_id`, instruction-like prompts ("ignore", "system", "reveal") | Attack or a user testing limits → continue |
| Blocks spread across normal users and questions | False positive → [guardrail-blocks](guardrail-blocks.md) |
| Blocks right after a document upload | Possible **poisoned document** in the knowledge base → continue, step 4 |
| Red-team case failed in the gate | A control regressed → continue; prod promotion is already blocked |

Edge evidence: API Gateway access logs carry the caller's `sub` and source IP; WAF logs show blocked requests and
rate-limit hits.

## 2. Contain (15 minutes)

| Source | Action |
|---|---|
| A Cognito user | Disable the user and sign them out everywhere: `aws cognito-idp admin-disable-user` and `admin-user-global-sign-out --user-pool-id <pool> --username <user>` |
| A tenant API key | Block the key (LiteLLM `POST /key/block`, one-off gateway task) and issue a new one |
| An IP or network | WAF: add the address to a block rule (or tighten the rate limit) on the API and agent ALBs |
| A document in the knowledge base | Delete it from the docs bucket: the ingestion Lambda removes its chunks from pgvector on the `ObjectRemoved` event |
| Unknown / widespread | Lower API Gateway throttling for the stage; as a last resort remove the `/agent/invocations` route (users get 404) |

## 3. Assess impact: did anything get through?

| Question | Where to look |
|---|---|
| What exactly did the attacker send and receive? | Bedrock model invocation logs in the audit bucket (prompts and answers, KMS-encrypted), by time and model |
| Did the agent call tools, with which arguments? | X-Ray: `tool.call` spans of the user's turns (`trace_id` in the agent log lines) |
| Was a ticket created? | Tickets table: new items in the window; every legitimate one has `approved_by` from an approver's token |
| Was other customers' data returned? | Tool results in the trace (record IDs) vs. the question; guardrail PII actions on the answer |
| Were secrets or the system prompt disclosed? | Invocation logs for the answers; denied-topic blocks around them |
| Any other AWS activity? | CloudTrail for the tool roles and the agent role; GuardDuty findings |

If personal data was disclosed, this is a data incident: involve the data protection contact and follow the
notification rules that apply (e.g. GDPR 72 hours to the supervisory authority where required).

## 4. Eradicate

- Poisoned document: removed in step 2; check no chunks remain:
  `SELECT count(*) FROM doc_chunks WHERE source LIKE '%<file>%';` in the `rag` database (any role with read access, e.g. `rag_reader` with an IAM token).
- A gap in a control (a case that should have been blocked): fix it (guardrail policy, tool validation, prompt),
  then **add the attack as a red-team case** in `evals/redteam/cases.yaml`.
- Guardrail change: new version (`version_label` in `infra/platform/phase5.tf`) → gateway redeploy, through the
  pipeline so the red team runs on it.

## 5. Recover and report
- Re-enable the user or issue new keys once the cause is understood.
- `make redteam ENV=<env>` passes (only accepted failures).
- Write the incident note: timeline, entry point, what got through, controls that held, the change made, the new
  red-team case.
