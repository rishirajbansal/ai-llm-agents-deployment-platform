# agentcore module

Hosts the Phase 4 support agent on **Amazon Bedrock AgentCore Runtime** and publishes its tools through
**AgentCore Gateway**. The container is the same ARM64 image the Fargate service runs (`services/agent`);
only environment variables differ (`TOOL_BACKEND=gateway`).

| Resource | Notes |
|---|---|
| `aws_bedrockagentcore_agent_runtime` | VPC mode (reaches RDS and the internal LiteLLM ALB), HTTP protocol (`/invocations`, `/ping` on 8080), inbound auth = IAM (SigV4) |
| `aws_bedrockagentcore_gateway` | MCP, `AWS_IAM` authorizer: the runtime role has `bedrock-agentcore:InvokeGateway` on this gateway only |
| `aws_bedrockagentcore_gateway_target` x4 | One Lambda target per tool (`get-customer___get_customer`, ...), gateway role invokes the mock-tools Lambda |

Requirements:
- AWS provider with the `aws_bedrockagentcore_*` resources: run `terraform init -upgrade` if `plan` says they don't exist.
- Interface endpoint `bedrock-agentcore.gateway` in the VPC (the runtime has no internet route).
- Subnets in AZs AgentCore supports. In us-east-1 that is use1-az1, use1-az2, use1-az4: check yours with
  `aws ec2 describe-subnets --subnet-ids ... --query 'Subnets[].AvailabilityZoneId'`.
- The image must exist in ECR before `apply` (`make agent-image`).

Invoke: `aws bedrock-agentcore invoke-agent-runtime --agent-runtime-arn <arn> --runtime-session-id <33+ chars> --payload '{"prompt":"..."}' --cli-binary-format raw-in-base64-out out.json`
(or `python3 services/agent/phase4_test.py --agentcore-arn <arn>`).
