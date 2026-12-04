# Terraform network module for LLMs & AI agents on AWS

Week 1 of the *Deploy LLMs & AI Agents on AWS* learning plan: a private network where
containerised AI services (FastAPI on ECS Fargate, Lambda, agents) call **Amazon Bedrock**,
pull images from **ECR**, read **Secrets Manager** and ship logs to **CloudWatch** without
ever touching the public internet.

```
                         VPC 10.20.0.0/16
 ┌───────────────────────────────────────────────────────────────┐
 │  Public subnets (/24)      ALB  ── (optional NAT)              │
 │  ─────────────────────────────────────────────────────────    │
 │  Private subnets (/20)     ECS tasks / Lambda / RDS            │
 │        │  HTTPS 443                                            │
 │        ▼                                                       │
 │  Interface endpoints (PrivateLink, private DNS)                │
 │    bedrock-runtime · ecr.api · ecr.dkr · logs · monitoring ·   │
 │    secretsmanager                                              │
 │  Gateway endpoint: S3 (ECR image layers, your buckets)         │
 └───────────────────────────────────────────────────────────────┘
```

## What it creates

| Resource | Notes |
|---|---|
| VPC | DNS support + hostnames on (required for endpoint private DNS) |
| Private subnets | One /20 per AZ, one route table per AZ |
| Public subnets + IGW | Optional (`create_public_subnets`), for an ALB or NAT; no auto public IPs |
| NAT gateways | `nat_gateway_mode`: `none` (default), `single` or `per_az` |
| Interface endpoints | Bedrock runtime, ECR API, ECR Docker, CloudWatch Logs, CloudWatch metrics, Secrets Manager; placed only in AZs where each service is offered |
| Endpoint security group | HTTPS 443 from the VPC CIDR and/or listed security groups |
| S3 gateway endpoint | Free; attached to private route tables |
| Default SG lockdown | Default security group has no rules |
| VPC flow logs | To CloudWatch Logs with retention and optional KMS |

## Usage

```hcl
module "network" {
  source = "../../modules/network"

  name                  = "llm-platform-dev"
  vpc_cidr              = "10.20.0.0/16"
  az_count              = 2
  create_public_subnets = true
  nat_gateway_mode      = "none"
}
```

Try it:

```bash
cd infra/envs/dev
terraform init
terraform plan
terraform apply
# ... experiment ...
terraform destroy   # interface endpoints bill hourly, so tear down when done
```

## Design choices worth knowing (good interview material)

- **No NAT by default.** With endpoints for every AWS service the app needs, private tasks have no
  route to the internet at all: smaller attack surface, no data leaving AWS's network, and no NAT
  data-processing charges on large model responses. Switch to `single` if the app must call
  third-party APIs (OpenAI, Anthropic API, etc.).
- **Private DNS on endpoints.** SDKs keep calling `bedrock-runtime.<region>.amazonaws.com`;
  DNS inside the VPC resolves it to the endpoint's private IPs, so no code changes.
- **ECR needs three endpoints:** `ecr.api` (auth/metadata), `ecr.dkr` (image manifest) and the
  **S3 gateway** endpoint (image layers live in S3). Fargate also needs `logs` for the awslogs driver.
- **Endpoint policies** add a second layer on top of IAM (see the Bedrock example, which allows only
  model invocation through the endpoint).
- **AZ-aware placement.** Bedrock runtime isn't offered in every AZ in every region; the module looks up
  each service's AZs and skips unsupported subnets instead of failing.

## Cost (rough, us-east-1)

- Each interface endpoint costs about **$0.01 per hour per AZ** plus a small per-GB charge.
  6 endpoints x 2 AZs is roughly **$85-90 per month** if left running.
- The S3 gateway endpoint is free. A NAT gateway is about $0.045/hour plus data processing.
- For learning: `apply`, test, `destroy` the same day.

## Inputs

| Name | Default | Description |
|---|---|---|
| `name` | (required) | Name prefix for resources |
| `vpc_cidr` | `10.20.0.0/16` | VPC CIDR |
| `az_count` | `2` | Number of AZs |
| `private_subnet_cidrs` / `public_subnet_cidrs` | derived | Explicit subnet CIDRs (optional) |
| `create_public_subnets` | `true` | Public subnets + IGW |
| `nat_gateway_mode` | `none` | `none`, `single`, `per_az` |
| `interface_endpoints` | 6 services | Service suffixes, e.g. add `bedrock-agent-runtime`, `sts`, `ssm`, `kms` |
| `endpoint_allowed_cidrs` | VPC CIDR | CIDRs allowed to the endpoints |
| `endpoint_allowed_security_group_ids` | `[]` | SGs allowed to the endpoints |
| `interface_endpoint_policies` | `{}` | Map of service => JSON policy |
| `s3_endpoint_policy` | `null` | JSON policy for the S3 endpoint |
| `enable_flow_logs` | `true` | VPC flow logs |
| `flow_logs_retention_days` | `30` | Log retention |
| `flow_logs_kms_key_arn` | `null` | KMS key for the log group |
| `tags` | `{}` | Extra tags |

## Outputs

`vpc_id`, `vpc_cidr`, `azs`, `private_subnet_ids`, `public_subnet_ids`, `private_route_table_ids`,
`nat_public_ips`, `endpoint_security_group_id`, `interface_endpoint_ids`, `s3_gateway_endpoint_id`,
`flow_log_group_name`.

## Next steps in the learning plan

1. ECR repository + ECS Fargate service for the FastAPI app, in `private_subnet_ids`, behind an ALB
   in `public_subnet_ids`.
2. Task role with `bedrock:InvokeModel` on specific model ARNs only.
3. Add the task security group to `endpoint_allowed_security_group_ids` and narrow
   `endpoint_allowed_cidrs`.
4. GitHub Actions pipeline with OIDC to run `terraform plan/apply` and deploy the container.
