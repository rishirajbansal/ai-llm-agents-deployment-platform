# api-edge module

API Gateway HTTP API with a Cognito JWT authorizer, a VPC link to internal ALB listeners, path rewrites, stage
throttling and JSON access logs (KMS). Give `vpc_link_security_group_id` to the backends'
`allowed_client_security_groups` (as `{ api_gateway = <sg> }`). Limits: 30 s integration timeout, buffered responses (no SSE).
