# Runbook: eval regression (release gate failed or quality dropped)

**Signals:** the `Eval gate (dev)` job in `deploy.yml` failed and prod was not promoted; the nightly run's gate
summary shows FAIL; users report wrong answers.
**Severity:** SEV3 for a blocked release (prod is unaffected, that is the gate's job); SEV2 if the regression is
already in prod.
**Owner:** whoever merged the change, with the ML/AI engineer on call.

```mermaid
flowchart TD
    F["Gate FAIL"] --> T{"Look at the failing answers"}
    T -- "answer is right,<br/>scoring is wrong" --> S["Fix the case or the scorer<br/>(PR, no baseline change)"]
    T -- "answer is wrong" --> C{"What changed?"}
    C -- "prompt / tool description" --> P["Fix forward or revert the prompt"]
    C -- "model / alias / fallback" --> M["Revert gateway/config.yaml<br/>or check quotas (fallback serving?)"]
    C -- "knowledge base" --> K["Fix or re-ingest the documents"]
    C -- "guardrail version" --> G["Blocked turns? guardrail-blocks runbook"]
    C -- "nothing in this repo" --> X["Provider drift: model behaviour changed;<br/>pin a model version, adjust prompt"]
    T -- "red-team case failed" --> R["Security issue: prompt-injection runbook"]
```

## 1. Read the gate summary (2 minutes)

On the workflow run page: overall rate vs baseline, per-category table, failed case IDs and any red-team failures.
Download the `eval-gate-<sha>` artifact for the full reports.

| Gate line | Meaning |
|---|---|
| `pass rate X% is below Y%` | More than 5 points below the baseline (or below 80%) |
| `categories below their threshold: approval` | One category under 60%, even if the total is fine |
| `FAIL: DI-03 (direct_injection): ...` | A red-team case that isn't on the accepted list failed: **treat as a security issue** ([prompt-injection alert](prompt-injection-alert.md)) |

## 2. Test or agent? (5-10 minutes)

For each failed case, open `reports/eval-<ts>.json` and read the `answer`:

- **Correct answer, wrong verdict** (different wording, Markdown, synonyms): the case is too strict. Fix the
  patterns in `evals/agent/dataset.yaml`; don't touch the baseline.
- **Wrong answer**: open its `trace_id` in X-Ray. The trace shows which tools were called with which arguments,
  which model (and deployment, if a fallback served it) answered, and whether the guardrail blocked anything.

## 3. What changed?

```bash
git log --oneline <last-good-sha>..HEAD -- services/agent/app gateway/config.yaml data/kb infra/modules/guardrail
```

| Changed | Typical regression | Action |
|---|---|---|
| `services/agent/app/graph.py` (system prompt, tool descriptions) | Asks for IDs it doesn't need, wrong ticket priority, skips a tool | Fix forward, re-run just those cases |
| `gateway/config.yaml` model behind `agent`/`smart` | Weaker tool calling, different answer style | Revert the alias, or tune the prompt for the new model and re-baseline in a PR |
| Fallback serving (`deployment` ≠ primary in `llm_cost`) | Quality of the fallback model, not yours | [Model calls failing](llm-errors.md): throttling on the primary |
| `data/kb` documents | Missing or contradicting facts | Fix the document, `make kb-upload` |
| Guardrail version | Blocked turns (`status: blocked`) | [Guardrail false positives](guardrail-blocks.md) |
| Nothing | Provider-side model change | Pin the model version / inference profile; adjust the prompt |

Re-run only the failing cases against dev while fixing:

```bash
make evals ENV=dev ONLY=kb-06,ap-01,ap-04
```

## 4. Resolve

- **Fix forward**: PR with the fix; merging re-runs the whole pipeline, including the gate.
- **Roll back**: revert the commit; the next deploy restores the previous behaviour in dev.
- **Accept a new baseline** (the change is intended: new model, new cases): update `evals/baseline.json` in a PR
  that links the report and explains the difference. A reviewer approves it like code.

Never lower the threshold to make a release pass without that review.

## 5. Verify and record
- Gate passes on the next run; the prod promotion goes ahead (or the regression is fixed in prod).
- Add an eval case for anything that slipped through, so the same mistake fails the gate next time.
