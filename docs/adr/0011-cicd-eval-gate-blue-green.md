# ADR 0011: CI/CD with an eval gate, build-once promotion and ECS blue/green

- Status: Accepted
- Date: 2026-12-04

## Context
Until Phase 8 everything was deployed from a laptop with `make`, with Terraform state in a local file. For an AI
platform the risky changes are often not code: a reworded system prompt, a different model behind an alias, a new
tool. They pass unit tests and still make the agent worse or easier to manipulate. The pipeline has to catch
that before production, without storing AWS keys in GitHub.

## Decision
- **State and identity (`infra/bootstrap`):** one S3 bucket (versioned, KMS, TLS only, S3-native locking) for
  every environment's state; GitHub's OIDC provider; per environment a read-only *plan* role (assumable by any
  PR of this repository and by master) and a *deploy* role (assumable only by jobs in the GitHub environment of
  the same name; prod's has a required reviewer). Deploy roles use AdministratorAccess: the platform manages
  IAM, KMS, VPC, RDS, Cognito, WAF and GuardDuty, and the boundary is *who* can assume the role.
- **Four workflows:** `ci.yml` (no AWS), `infra.yml` (plans as PR comments), `deploy.yml` (the only writer),
  `nightly.yml` (drift, full evals, cost). Applying only from `deploy.yml` means one writer per environment;
  `infra.yml` doesn't apply on merge (that would race `deploy.yml` on the same state).
- **Eval gate between dev and prod:** the agent eval set and the red team run against dev after every deploy;
  `evals/gate.py` fails on a pass-rate drop of more than 5 points from `evals/baseline.json`, a category below
  its threshold, or any red-team failure not explicitly accepted. The baseline only changes in a reviewed PR.
- **Build once, promote the artifact:** images are tagged with the git SHA, pushed to dev's ECR, and copied to
  prod's ECR digest-for-digest (`docker buildx imagetools create`) after the gate; prod never rebuilds.
- **ECS native blue/green in prod** (`deployment_strategy = BLUE_GREEN`): a second target group and a
  production listener rule that ECS shifts; 10-minute bake; the service's 5xx and no-healthy-target alarms roll
  back automatically. Dev stays ROLLING. Alarms that pin a target group were changed to survive the switch
  (latency on the whole ALB; healthy hosts summed over both target groups); request-count autoscaling is off for
  blue/green services (that metric is per target group), CPU scaling remains.
- **Database sign-in without a deploy-order flag:** the gateway decides at start (`gateway/db_auth.py`), so a
  fresh environment deploys in one apply. Tenant keys are provisioned by a one-off ECS task (no ECS Exec), which
  works in prod and in CI.

## Consequences
- A bad prompt or model change merged to master stops at the gate: dev shows it, prod never gets it.
- The eval gate costs about $0.30 and ~10 minutes per merge, plus dev's running cost; `DEPLOY_ENABLED` switches
  the deploy pipeline off while dev is torn down.
- PRs are not evaluated against a live agent (no per-PR environment); the gate runs after merge, before prod.
  A manual run of `deploy.yml` on a branch deploys it to dev and runs the gate without promoting.
- Not verified yet in a real account: ECS blue/green with these listener rules and alarm rollback, and
  cross-account promotion. Try blue/green in dev first (`deployment_strategy = "BLUE_GREEN"` in
  `infra/envs/dev/main.tf`) before the first prod release.
