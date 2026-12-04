# ADR 0001: Private subnets without NAT, AWS access through VPC endpoints

- Status: Accepted
- Date: 2026-11-24

## Context
The platform sends prompts that may contain sensitive data to Amazon Bedrock. A NAT gateway would give
tasks a general route to the internet and charges per GB processed.

## Decision
Private subnets have no internet route. Tasks reach Bedrock, ECR, CloudWatch, Secrets Manager and SSM
through interface endpoints (private DNS on) and S3 through a gateway endpoint. Task security groups allow
egress only to the endpoint security group and the S3 prefix list.

## Consequences
- Smaller attack surface; traffic to AWS services stays on the AWS network.
- Interface endpoints cost about $0.01/hour per AZ each, so dev environments must be destroyed after use.
- Third-party APIs (e.g. OpenAI) need `nat_gateway_mode = "single"` and `allow_internet_egress = true`.
