# Cognito user pool: who may use the support agent and the API.
#   - sign-in with e-mail (verified), strong passwords, optional TOTP MFA, account takeover basics
#   - groups: "agents" (use the agent), "approvers" (may also approve/reject ticket drafts)
#   - one public app client: hosted login (authorization code + PKCE) for people, and admin-initiated
#     password auth for scripted tests (needs IAM: cognito-idp:AdminInitiateAuth, never usable anonymously)
# The agent and API Gateway trust the ID token (contains e-mail and cognito:groups).

data "aws_region" "current" {}

locals {
  tags   = merge(var.tags, { "terraform-module" = "cognito" })
  issuer = "https://cognito-idp.${data.aws_region.current.region}.amazonaws.com/${aws_cognito_user_pool.this.id}"
}

resource "aws_cognito_user_pool" "this" {
  name                     = var.name
  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]
  mfa_configuration        = var.mfa # OPTIONAL in dev, ON in prod
  deletion_protection      = var.deletion_protection ? "ACTIVE" : "INACTIVE"

  software_token_mfa_configuration {
    enabled = true
  }

  password_policy {
    minimum_length                   = 14
    require_lowercase                = true
    require_uppercase                = true
    require_numbers                  = true
    require_symbols                  = true
    temporary_password_validity_days = 3
  }

  admin_create_user_config {
    allow_admin_create_user_only = true # no self sign-up: staff accounts are created by an admin
  }

  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }

  user_attribute_update_settings {
    attributes_require_verification_before_update = ["email"]
  }

  tags = local.tags
}

resource "aws_cognito_user_pool_domain" "this" {
  domain       = var.domain_prefix # https://<prefix>.auth.<region>.amazoncognito.com (managed login)
  user_pool_id = aws_cognito_user_pool.this.id
}

resource "aws_cognito_user_group" "agents" {
  name         = "agents"
  user_pool_id = aws_cognito_user_pool.this.id
  description  = "Support staff: may use the agent"
}

resource "aws_cognito_user_group" "approvers" {
  name         = "approvers"
  user_pool_id = aws_cognito_user_pool.this.id
  description  = "May approve or reject ticket drafts created by the agent"
}

resource "aws_cognito_user_pool_client" "app" {
  name         = "${var.name}-app"
  user_pool_id = aws_cognito_user_pool.this.id

  generate_secret                      = false # public client (browser/CLI) with PKCE
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"]
  callback_urls                        = var.callback_urls
  logout_urls                          = var.logout_urls

  explicit_auth_flows = [
    "ALLOW_USER_SRP_AUTH",
    "ALLOW_REFRESH_TOKEN_AUTH",
    "ALLOW_ADMIN_USER_PASSWORD_AUTH", # scripted tests via AdminInitiateAuth (IAM-authenticated)
  ]

  id_token_validity      = 60
  access_token_validity  = 60
  refresh_token_validity = 12
  token_validity_units {
    id_token      = "minutes"
    access_token  = "minutes"
    refresh_token = "hours"
  }

  prevent_user_existence_errors = "ENABLED"
  enable_token_revocation       = true
  read_attributes               = ["email", "email_verified", "name"]
  write_attributes              = ["name"]
}
