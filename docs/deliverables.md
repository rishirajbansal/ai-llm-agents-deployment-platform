# Deliverables guide

How each document in this set becomes a client deliverable. The structure, diagrams and checklists carry over;
the numbers, names and decisions are replaced with the client's.

> [!TIP]
> Fork the document, keep the section headings, and replace every value marked in the table below. A reviewer
> should be able to tell which numbers were measured for this client (and how) and which are estimates.

## Deliverable map

| Document | Client deliverable | Typical engagement | Replace | Keep |
|---|---|---|---|---|
| [Architecture](architecture.md) | Solution architecture document | Design review, build | Components, models, regions, sizes, flows that differ | Views (context, components, network, flows), environment table, failure-handling table |
| [Security](security.md) | Threat model and controls review | Security review, pre-launch assessment | Trust boundaries, data classes, control status, red-team results, residual risks | OWASP mapping structure, control layers, checklist |
| [Cost report](cost-report.md) | Cost model and recommendation | Cost optimisation, build vs buy, Bedrock vs self-hosted | Volumes, prices, measured tokens and latency, break-even | Method, unit economics formula, levers table |
| [Evals](evals.md) | Quality baseline report | AI quality assessment, release readiness | Dataset, categories, thresholds, baseline, failures | Scoring method, gate rules, "add a case" procedure |
| [SLOs](slos.md) | SLO and alerting design | Production readiness, operations handover | Targets, alarms, routing, load-test results | SLI definitions, error budget policy |
| [CI/CD](cicd.md) | Release process design | DevOps / MLOps setup | Accounts, environments, approvers, gate thresholds | Pipeline stages, OIDC model, rollback design |
| [ADRs](adr/README.md) | Decision log | Any architecture engagement | Context and decisions | Template, index format |
| [Runbooks](runbooks/README.md) | Operations handbook | Support retainer, handover | Alarm names, thresholds, contacts, commands for their stack | Runbook template, incident flow, severity table |

## Engagement packages

| Package | Documents | Effort (indicative) |
|---|---|---|
| **AI platform review** (as-is assessment) | Architecture (as-is), security (threat model + gaps), cost report (current spend + levers), 5 ADR-style recommendations | 1-2 weeks |
| **Production readiness** (before launch) | Evals baseline, SLOs + alarms, runbooks for the top 5 failures, release process with an eval gate | 2-3 weeks |
| **Build** (this platform, adapted) | All documents, plus the Terraform and pipeline | 4-8 weeks |

## Checklist before sending a document to a client

- [ ] Every number states its source (measured run, price list, estimate) and date.
- [ ] Diagrams show the client's components, not this repository's names, where they differ.
- [ ] Commands and file paths refer to the client's repository (or are removed from an executive version).
- [ ] Residual risks and open decisions are listed, not hidden.
- [ ] No internal identifiers: account IDs, ARNs, hostnames, user names, keys.
- [ ] A one-paragraph summary at the top that a non-technical reader can act on.
