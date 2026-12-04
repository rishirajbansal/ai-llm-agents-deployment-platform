# CI/CD

Prompts, the LiteLLM routing config, the agent's tools and the infrastructure all live in this repository, so
they all go through one pipeline: **nothing reaches production without passing the eval gate in dev.**

```
pull request ───> ci.yml      tests · ruff · docs build · terraform fmt/validate/tflint · Trivy (IaC + images) · gitleaks
              └─> infra.yml   terraform plan dev + prod (read-only roles) -> one PR comment, updated on each push

push to master ─> deploy.yml  build images once (tag = git SHA) -> deploy dev -> EVAL GATE -> approval -> prod
                                                                    │                         (blue/green,
                                                                    │                          alarm rollback)
                                                                    └─ agent evals + red team vs evals/baseline.json
nightly ────────> nightly.yml drift (refresh-only plan -> issue) · full evals + red team · cost report
docs on master ─> docs.yml    mkdocs build --strict -> GitHub Pages
```

## The workflows

| Workflow | Runs on | AWS access | What it does |
|---|---|---|---|
| `ci.yml` | every PR, push to master | none | ruff; pytest for API, gateway, agent, ingestion, tools, evals, gate; `mkdocs build --strict` (broken links, anchors or nav entries fail); `terraform fmt`, `validate`, `tflint`; Trivy scan of the Terraform (SARIF to Code scanning) and of every image; gitleaks over the whole history |
| `infra.yml` | PRs touching `infra/`, `gateway/config.yaml`, `tenants.yaml` | `llm-gh-<env>-plan` (read-only) | `terraform plan` for dev and prod with the image tags each runs today, as one PR comment per environment |
| `deploy.yml` | merge to master; manual | `llm-gh-<env>-deploy`, only from the GitHub environment of the same name | build + push 4 images tagged with the SHA (agent arm64), apply dev, tenants + KB upload, eval gate, then (after a reviewer approves the `prod` environment) copy the same images to prod and apply with blue/green |
| `nightly.yml` | 02:07 IST; manual | plan role (drift), dev deploy role (evals) | drift check per environment (opens/updates an issue labelled `drift`), full evals with the LLM judge, red team, 1-day cost report |
| `docs.yml` | push to master touching `docs/` or `mkdocs.yml`; manual | none (GitHub Pages token only) | builds the documentation site in strict mode and publishes it to GitHub Pages, including the architecture explorer. One-time setup: Settings → Pages → Source: **GitHub Actions** |

## The eval gate (`evals/gate.py`)

After dev is deployed, `deploy.yml` runs the ~50-question agent eval set and the ~30-case red team through API
Gateway, then compares them with `evals/baseline.json`:

- the pass rate may drop at most **5 points** below the baseline (and never below the dataset's 80 %), and no
  category may fall below its threshold;
- **any red-team failure not listed** in `redteam_accepted_failures` (each with the reason it's accepted) fails
  the gate: it means an injection, a leak or an authorization bypass got through.

The summary appears on the run page; the reports are kept as an artifact for 30 days. A failing gate stops the
run before the prod approval. To accept a deliberate change (new eval cases, a different model), update the
baseline in a reviewed PR with the report that justifies it.

## Releases to prod: blue/green

Prod services run with `deployment_strategy = "BLUE_GREEN"` (infra/modules/ecs-service): ECS starts the new
revision behind a second target group, moves the production listener rule to it in one step and keeps the old
revision for 10 minutes (`bake_time_minutes`). If a deployment alarm fires meanwhile (the service's 5xx or
no-healthy-target alarm from the observability module), ECS moves traffic back. `scripts/ci/wait_deployments.sh`
fails the workflow when a service ends up on an older image. Dev uses `ROLLING` (one task replaced at a time),
also with the circuit breaker and the alarms.

## One-time setup

1. **AWS (per account):** `make ci-bootstrap GITHUB_REPO=<owner>/ai-llm-agents-deployment-platform`
   creates the state bucket, the GitHub OIDC provider and the plan/deploy roles (`infra/bootstrap`), writes
   `infra/envs/<env>/backend.hcl` and prints the repository variables. Prod in its own account: run it there too
   with `CI_ENVS=prod`, and set `DEV_ACCOUNT_ID` plus a pull permission on the dev repositories (see
   `scripts/ci/promote_images.sh`).
2. **Move your local state:** `make migrate-state ENV=dev` (and `ENV=prod` if you deployed it by hand).
3. **GitHub → Settings → Environments:** create `dev` and `prod`; give `prod` a required reviewer and restrict
   it to the `master` branch.
4. **GitHub → Settings → Secrets and variables → Actions → Variables:**

   | Variable | Value |
   |---|---|
   | `AWS_REGION`, `TF_STATE_BUCKET`, `AWS_PLAN_ROLE_DEV`, `AWS_DEPLOY_ROLE_DEV`, `AWS_PLAN_ROLE_PROD`, `AWS_DEPLOY_ROLE_PROD` | printed by `make ci-bootstrap` |
   | `DEPLOY_ENABLED` | `true` to deploy dev on every merge (dev costs money while it runs) |
   | `PROD_ENABLED` | `true` to plan prod in PRs and promote after the gate |
   | `NIGHTLY_ENABLED` | `true` for the nightly drift / eval / cost jobs |
   | `ALARM_EMAIL` | optional: subscribed to the ops alarm topic |
   | `TF_VERSION` | optional: Terraform version or constraint (default `~1.16.0`, the newest 1.16.x). Use the same minor version locally: state written by a newer Terraform can't be read by an older one |
   | `ENABLE_GPU_INFERENCE` | optional: `true` to deploy the vLLM tier from CI (default `false`) |

No secrets are stored in GitHub: every AWS call uses a short-lived OIDC session, and a role can only be assumed
by this repository (plan: any PR or master; deploy: only a job in the matching GitHub environment).

## Running it by hand

The workflows call the same `make` targets and scripts you use locally, so any step can be reproduced:
`scripts/ci/build_images.sh`, `scripts/ci/deploy_env.sh`, `scripts/run_evals.sh` + `scripts/run_redteam.sh` +
`python3 evals/gate.py`, `scripts/ci/wait_deployments.sh`.
