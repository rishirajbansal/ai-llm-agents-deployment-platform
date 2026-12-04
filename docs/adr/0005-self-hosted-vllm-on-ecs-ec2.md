# ADR 0005: Self-hosted vLLM on ECS with EC2 GPU instances, scaled to zero outside working hours

- Status: Accepted
- Date: 2026-11-29

## Context
Some tenants need a model whose weights and inference stay on our own instances (data residency, fixed cost per
hour instead of per token, or open models fine-tuned later). The rest of the platform already runs on ECS with no
internet route. GPU instances cost ~$0.80/hour or more, and dev only needs them during working hours.

## Decision
- **ECS on EC2** with an Auto Scaling group using the ECS GPU-optimized AL2023 AMI, a capacity provider with managed
  scaling and managed draining. Fargate has no GPUs; EKS would add a second orchestrator.
- **vLLM** (`vllm/vllm-openai`, mirrored into ECR, pinned tag) serving one model, behind an internal ALB, with an API key.
- **Weights in S3**, copied by an init container into a host folder before vLLM starts; vLLM runs fully offline.
- **Schedule**: ECS service and ASG scaled to 0 outside working hours (dev), off in prod.
- **LiteLLM route `private`** with an internal chargeback price, falling back to `fast` when the GPU tier is off.

## Alternatives considered
- **SageMaker real-time endpoints**: managed, but slower to iterate, no scale-to-zero on a schedule without extra
  automation, and a separate stack from the rest of the platform.
- **Bedrock Custom Model Import**: no GPUs to run, but limited architectures and per-copy pricing; good for prod later.
- **Download from Hugging Face at start**: needs a NAT gateway and internet egress; breaks ADR 0001.
- **Bake weights into the image**: 25+ GB images, slow pulls, a rebuild for every model change.
- **Run:ai streamer straight from S3**: faster loads, but more moving parts; revisit when cold start matters.

## Consequences
- ~15 minutes cold start each morning (boot, image pull, weights, load); documented `make gpu-on` for ad-hoc use.
- In dev, `private` requests after hours are answered by Bedrock (fallback). Remove the fallback where data must
  never leave the self-hosted tier.
- New AMI versions roll instances via instance refresh; pin `ami_ssm_parameter` to a version for change control.
- Needs a G-instance vCPU quota.
