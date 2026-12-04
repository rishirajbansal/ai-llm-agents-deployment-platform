# guardrail module

Bedrock Guardrail + pinned version used by the LiteLLM gateway (`gateway/config.yaml` -> `guardrails`) on input
and output of every model call: prompt-attack filter (HIGH, input), harmful content (MEDIUM), denied topics
(secrets disclosure, bulk customer export), PII anonymized (e-mail, phone, name, address) or blocked (cards, SSN,
AWS keys, passwords, LiteLLM keys). Change the policy, bump `version_label`, apply: a new version is created.
