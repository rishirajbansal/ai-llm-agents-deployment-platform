################################################################################
# The whole platform (Phases 1-7) as one module. infra/envs/dev and infra/envs/prod call it with their own
# sizes and protections, so the two environments can't drift apart: a change here reaches both.
# Providers are configured in the environment root, not here.
################################################################################

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = ">= 2.4"
    }
    http = {
      source  = "hashicorp/http"
      version = ">= 3.4"
    }
  }
}
