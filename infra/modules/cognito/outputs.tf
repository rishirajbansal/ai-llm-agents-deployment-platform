output "user_pool_id" {
  description = "User pool ID."
  value       = aws_cognito_user_pool.this.id
}

output "user_pool_arn" {
  description = "User pool ARN (IAM for admin calls)."
  value       = aws_cognito_user_pool.this.arn
}

output "client_id" {
  description = "App client ID (the audience of ID tokens)."
  value       = aws_cognito_user_pool_client.app.id
}

output "issuer" {
  description = "OIDC issuer URL."
  value       = local.issuer
}

output "jwks_url" {
  description = "Public signing keys of the pool."
  value       = "${local.issuer}/.well-known/jwks.json"
}

output "login_url" {
  description = "Managed login page (authorization code + PKCE)."
  value       = "https://${aws_cognito_user_pool_domain.this.domain}.auth.${data.aws_region.current.region}.amazoncognito.com"
}
