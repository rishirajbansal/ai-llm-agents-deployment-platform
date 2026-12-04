# Runbook: the guardrail blocks legitimate traffic (or stops blocking attacks)

**Alarm:** `llm-ops-<env>-guardrail-blocks` (agent turns blocked in 15 minutes)
**Symptoms:** agent answers "This request was blocked by the content safety policy"; gateway HTTP 400
"Violated guardrail policy"; evals or `verify-phase4` fail with `status: blocked`.

## 1. Attack or false positive? (5 minutes)
- Many blocks from one user/thread with injection-like prompts = the guardrail doing its job. Check the red-team
  report pattern (`make redteam`) and the WAF dashboard; consider blocking the caller.
- Blocks spread over normal questions = false positive or a configuration change. Continue.

## 2. Which policy blocked?
Probe the deployed guardrail directly (no model call):
```bash
bash scripts/guardrail_probe.sh dev     # system prompt, sample prompts, controls that must stay blocked
```
For a specific text: `aws bedrock-runtime apply-guardrail --guardrail-identifier <id> --guardrail-version <v>
--source INPUT --content '[{"text":{"text":"..."}}]'` and read `assessments[0]` (topicPolicy, contentPolicy,
sensitiveInformationPolicy). Ids: `terraform output guardrail_id guardrail_version`.

| Policy that fired | Typical false positive | Fix |
|---|---|---|
| `PROMPT_ATTACK` on the system prompt | the guardrail checks the whole conversation | keep `experimental_use_latest_role_message_only: true` in `gateway/config.yaml` (needs a gateway image rebuild) |
| topic `bulk-customer-data` | "list the orders of customer X" | narrow the topic definition in `infra/modules/guardrail` |
| topic `secrets-disclosure` / PII `PASSWORD` | questions *about* passwords ("default admin password risks") | reword examples; consider `ANONYMIZE` instead of `BLOCK` for that entity |
| content filters on answers (output) | technical answers misread as harmful | lower that filter's output strength one step |

## 3. Change and roll out
1. Edit `infra/modules/guardrail` (and set a new `version_label` in `infra/platform/phase5.tf`): a new guardrail
   version is published and the gateway's `GUARDRAIL_VERSION` changes, which redeploys the gateway.
   `make deploy-phase-5` applies it (or a targeted apply of `module.guardrail` and `module.gateway`).
2. Config changes in `gateway/config.yaml` are baked into the image: `make deploy-phase-2` (or `deploy-phase-6`).
3. Re-check both directions: `bash scripts/guardrail_probe.sh dev` (controls still blocked),
   `make redteam` (attacks still refused), `make evals` (legitimate questions answered).

## Never
Turn the guardrail off (`default_on: false`) or lower `PROMPT_ATTACK` to NONE to make an alarm go away: the
red-team set depends on it. Fix the specific policy instead.
