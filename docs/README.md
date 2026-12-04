# Documentation

Everything needed to understand, operate, assess and extend the platform. Each document is written so it can be
handed to a client as-is or reused as a template (see the [deliverables guide](deliverables.md)).

## Start here, by role

| You are… | You want to know… | Read, in this order |
|---|---|---|
| **Executive / product owner** | What it does, what it costs, what the risks are | [architecture overview](architecture.md) (context diagram) → [cost report](cost-report.md) (summary) → [security](security.md) (summary) |
| **CTO / architect** | How it is built and why | [architecture](architecture.md) → [ADRs](adr/README.md) → [SLOs](slos.md) |
| **Security / compliance** | Threats, controls, evidence, residual risk | [security](security.md) → [ADR 0007](adr/0007-security-layers.md) → [evals: red team](evals.md#red-team) |
| **Finance / budget owner** | Cost per request, at volume, and how to control it | [cost report](cost-report.md) → [cost-spike runbook](runbooks/cost-spike.md) |
| **ML / AI engineer** | How quality is measured and protected | [evals](evals.md) → [CI/CD: the eval gate](cicd.md#the-eval-gate-evalsgatepy) |
| **Platform / DevOps engineer** | How to deploy, release and change it | [deploy runbook](runbooks/deploy.md) → [CI/CD](cicd.md) → [architecture: environments](architecture.md#environments) |
| **On call** | What to do when an alarm fires | [runbooks](runbooks/README.md) (alarm → runbook table) |

## Document catalogue

| Document | What it contains | Who it convinces |
|---|---|---|
| [Architecture](architecture.md) | Context and component views, network layout, request flows (chat, RAG, agent with approval), data stores, environments, scaling, failure handling | Technical buyers, CTOs |
| [Security](security.md) | Trust boundaries, threat model mapped to the OWASP Top 10 for LLM Applications, controls, red-team evidence, residual risks, checklist | Regulated clients: healthcare, finance |
| [Cost report](cost-report.md) | Unit economics, benchmark method and results, model and volume comparison, fixed costs, cost levers | Founders, budget owners |
| [Evals](evals.md) | Eval dataset, scoring, baseline, red team, release gate, how to add cases | Teams worried about wrong answers |
| [SLOs](slos.md) | Service level indicators and objectives, alarms, error budget policy, load-test capacity | Operations-minded clients |
| [CI/CD](cicd.md) | Workflows, OIDC roles, eval gate, build-once promotion, blue/green, setup | Engineering leads |
| [ADRs](adr/README.md) | 11 decision records: context, decision, alternatives, consequences | Senior engineers who test your judgment |
| [Runbooks](runbooks/README.md) | Alarm-to-runbook map, incident flow, step-by-step diagnosis for each failure | Clients hiring for ongoing support |
| [Deliverables guide](deliverables.md) | How each document becomes a client deliverable, what to replace | Consultants reusing this set |

## Conventions

- **Diagrams** are [Mermaid](https://mermaid.js.org/): they render on GitHub and in the docs site, and live in
  the same file as the text, so they change in the same pull request as the code.
- **Numbers** come from runs of this platform (reports in `reports/`, git-ignored): each one says where it comes
  from and when it was measured. Rough estimates are marked "≈".
- **Commands** use the Makefile (`make help`) or a script in `scripts/`, so every step can be repeated.
- **Environments**: `dev` (small, everything destroyable) and `prod` (HA, protected). `<env>` in a command means
  either.

## Browse as a site

```bash
pip install -r docs/requirements.txt
mkdocs serve          # http://127.0.0.1:8000: search, navigation, rendered diagrams, dark mode
mkdocs build --strict # static site in site/ (fails on broken links)
```
