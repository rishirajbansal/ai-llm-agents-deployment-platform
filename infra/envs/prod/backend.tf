# Remote state in the S3 bucket created by infra/bootstrap (make ci-bootstrap), shared by your machine and CI.
# The settings come from backend.hcl next to this file (written by make ci-bootstrap, git-ignored) or, in CI,
# from -backend-config flags (bucket from the TF_STATE_BUCKET repository variable):
#   bucket       = "llm-platform-tfstate-<account>-<region>"
#   key          = "llm-platform/prod/terraform.tfstate"
#   region       = "us-east-1"
#   encrypt      = true
#   use_lockfile = true   # S3-native locking (Terraform >= 1.10)
#
# First time on a machine that still has a local terraform.tfstate: make migrate-state ENV=prod
terraform {
  backend "s3" {}
}
