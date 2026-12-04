################################################################################
# One-time setup per AWS account, applied by hand with local state (make ci-bootstrap):
#   - an S3 bucket for the Terraform state of every environment (versioned, encrypted, TLS only, S3-native locking)
#   - the GitHub Actions OIDC identity provider: workflows get short-lived AWS credentials, no stored keys
#   - per environment, two roles GitHub can assume:
#       llm-gh-<env>-plan    read-only + state lock; any pull request and the master branch (plans, drift checks)
#       llm-gh-<env>-deploy  applies Terraform, pushes images, runs the eval gate; only jobs that run in the
#                            GitHub environment <env> (prod: protected by a required reviewer)
#
# Its own state stays local (infra/bootstrap/terraform.tfstate, git-ignored): it creates the bucket the rest
# needs, and it changes rarely. If prod lives in another account, apply this there too with environments = ["prod"].
################################################################################

terraform {
  required_version = ">= 1.10.0" # S3-native state locking (use_lockfile)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0, < 7.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "ai-llm-agents-deployment-platform"
      Component = "ci-bootstrap"
      ManagedBy = "terraform"
    }
  }
}

variable "region" {
  description = "Region of the state bucket (and of the environments)."
  type        = string
  default     = "us-east-1"
}

variable "github_repository" {
  description = "GitHub repository allowed to assume the roles, as owner/name (e.g. rishirajbansal/ai-llm-agents-deployment-platform)."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "Use owner/name."
  }
}

variable "github_owner_id" {
  description = "Numeric GitHub owner (user or organization) ID. With github_repository_id, the roles trust only the immutable subject format; unset, they accept the name-based and the immutable format. gh api /repos/<owner>/<repo> --jq .owner.id"
  type        = string
  default     = null
}

variable "github_repository_id" {
  description = "Numeric GitHub repository ID (gh api /repos/<owner>/<repo> --jq .id). See github_owner_id."
  type        = string
  default     = null
}

variable "environments" {
  description = "Environments deployed from this account."
  type        = list(string)
  default     = ["dev", "prod"]
}

variable "create_oidc_provider" {
  description = "Create the GitHub OIDC provider. false if the account already has token.actions.githubusercontent.com."
  type        = bool
  default     = true
}

variable "deploy_policy_arns" {
  description = <<-EOT
    Managed policies of the deploy roles. The platform creates IAM roles, KMS keys, VPCs, RDS, Lambda, Cognito,
    WAF, GuardDuty and more, so the default is AdministratorAccess, bounded by who can assume the role (one
    repository, one GitHub environment, a required reviewer for prod). Tighten with your own policy if needed.
  EOT
  type        = list(string)
  default     = ["arn:aws:iam::aws:policy/AdministratorAccess"]
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account   = data.aws_caller_identity.current.account_id
  partition = data.aws_partition.current.partition
  bucket    = "llm-platform-tfstate-${local.account}-${var.region}"
  oidc_host = "token.actions.githubusercontent.com"
  oidc_arn  = var.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn
  repo      = var.github_repository
  owner     = split("/", var.github_repository)[0]
  repo_name = split("/", var.github_repository)[1]

  # GitHub OIDC subject prefixes. Repositories created, renamed or transferred after mid-July 2026 get the
  # immutable format "repo:<owner>@<owner_id>/<repo>@<repo_id>:..."; older ones keep "repo:<owner>/<repo>:...".
  # With both IDs set only the exact immutable prefix is trusted; otherwise both formats are, for this owner
  # name and repository name only.
  pinned           = var.github_owner_id != null && var.github_repository_id != null
  immutable_prefix = "repo:${local.owner}@${coalesce(var.github_owner_id, "*")}/${local.repo_name}@${coalesce(var.github_repository_id, "*")}"
  subject_prefixes = local.pinned ? [local.immutable_prefix] : ["repo:${local.repo}", local.immutable_prefix]
}

################################################################################
# State bucket
################################################################################

resource "aws_s3_bucket" "state" {
  bucket = local.bucket

  lifecycle {
    prevent_destroy = true # the state of every environment
  }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled" # recover from a bad apply or a corrupted state
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "aws:kms" # state holds secrets (random_password results)
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    id     = "old-state-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }
}

data "aws_iam_policy_document" "state_bucket" {
  statement {
    sid       = "TlsOnly"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket     = aws_s3_bucket.state.id
  policy     = data.aws_iam_policy_document.state_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.state]
}

################################################################################
# GitHub OIDC provider
################################################################################

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_oidc_provider ? 1 : 0
  url            = "https://${local.oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1
  url   = "https://${local.oidc_host}"
}

################################################################################
# Roles per environment
################################################################################

# plan: pull requests (any branch of this repository) and the master branch (scheduled drift checks)
data "aws_iam_policy_document" "plan_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike"
      variable = "${local.oidc_host}:sub"
      values   = flatten([for p in local.subject_prefixes : ["${p}:pull_request", "${p}:ref:refs/heads/master"]])
    }
  }
}

# deploy: only jobs that declare `environment: <env>` (GitHub puts it in the token's sub claim)
data "aws_iam_policy_document" "deploy_trust" {
  for_each = toset(var.environments)

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringLike" # the immutable format's IDs are matched by "@*" when they aren't pinned
      variable = "${local.oidc_host}:sub"
      values   = [for p in local.subject_prefixes : "${p}:environment:${each.key}"]
    }
  }
}

resource "aws_iam_role" "plan" {
  for_each             = toset(var.environments)
  name                 = "llm-gh-${each.key}-plan"
  assume_role_policy   = data.aws_iam_policy_document.plan_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_read_only" {
  for_each   = toset(var.environments)
  role       = aws_iam_role.plan[each.key].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/ReadOnlyAccess"
}

# ReadOnlyAccess can't read secret values or take the state lock; a plan needs both (it refreshes the
# secret versions Terraform manages and holds the S3 lock while it runs).
data "aws_iam_policy_document" "plan_extra" {
  for_each = toset(var.environments)

  statement {
    sid       = "StateLock"
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${aws_s3_bucket.state.arn}/llm-platform/${each.key}/terraform.tfstate.tflock"]
  }
  statement {
    sid       = "ManagedSecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["arn:${local.partition}:secretsmanager:${var.region}:${local.account}:secret:llm-${each.key}/*"]
  }
  statement {
    sid       = "DecryptViaSecretsManager"
    actions   = ["kms:Decrypt"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${var.region}.amazonaws.com", "s3.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "plan_extra" {
  for_each = toset(var.environments)
  name     = "state-lock-and-secrets"
  role     = aws_iam_role.plan[each.key].id
  policy   = data.aws_iam_policy_document.plan_extra[each.key].json
}

resource "aws_iam_role" "deploy" {
  for_each             = toset(var.environments)
  name                 = "llm-gh-${each.key}-deploy"
  assume_role_policy   = data.aws_iam_policy_document.deploy_trust[each.key].json
  max_session_duration = 3600 * 3 # a full deploy (RDS, AgentCore) + eval gate can take well over an hour
}

resource "aws_iam_role_policy_attachment" "deploy" {
  for_each = { for p in setproduct(var.environments, var.deploy_policy_arns) : "${p[0]}|${p[1]}" => { env = p[0], arn = p[1] } }

  role       = aws_iam_role.deploy[each.value.env].name
  policy_arn = each.value.arn
}

################################################################################
# Outputs: what to put in GitHub (Settings -> Environments / Variables) and in backend.hcl
################################################################################

output "state_bucket" {
  description = "S3 bucket with the Terraform state of every environment."
  value       = aws_s3_bucket.state.bucket
}

output "plan_role_arns" {
  description = "Read-only roles for plans and drift checks, by environment."
  value       = { for e, r in aws_iam_role.plan : e => r.arn }
}

output "deploy_role_arns" {
  description = "Deploy roles, by environment (assumable only from the GitHub environment of the same name)."
  value       = { for e, r in aws_iam_role.deploy : e => r.arn }
}

output "github_variables" {
  description = "Repository variables the workflows read (Settings -> Secrets and variables -> Actions -> Variables)."
  value = merge(
    { AWS_REGION = var.region, TF_STATE_BUCKET = aws_s3_bucket.state.bucket },
    { for e, r in aws_iam_role.plan : "AWS_PLAN_ROLE_${upper(e)}" => r.arn },
    { for e, r in aws_iam_role.deploy : "AWS_DEPLOY_ROLE_${upper(e)}" => r.arn },
  )
}
