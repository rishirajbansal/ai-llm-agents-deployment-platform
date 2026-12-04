# gpu-inference

Self-hosted LLM on GPUs: **ECS on EC2** (Auto Scaling group with the ECS GPU-optimized AL2023 AMI), a **vLLM**
container serving an OpenAI-compatible API, model **weights pulled from S3**, an internal ALB, and a
**working-hours schedule** that scales everything to zero at night and on weekends.

```
            working hours (schedule)                                   S3 weights bucket
                    │                                                   models/qwen3-8b/*
LiteLLM ──► internal ALB :80 ──► ECS service (capacity provider) ──► task on g6.xlarge (1x L4 24 GB)
"private"   (vLLM API key)        managed scaling → ASG              ├─ weights-sync (init): S3 → /opt/models
                                                                      └─ vllm: --model /models (read-only)
```

## How it fits together

| Piece | Choice | Why |
|---|---|---|
| Compute | ASG, mixed instances `g6.xlarge` → `g5.xlarge`, on-demand (Spot optional) | Two 24 GB GPU types widen capacity; same vLLM settings work on both |
| AMI | `/aws/service/ecs/optimized-ami/amazon-linux-2023/gpu/recommended/image_id` | NVIDIA driver + container toolkit + ECS agent, patched by AWS; new AMI on each apply → instance refresh |
| Disk | 200 GiB gp3, 500 MB/s, encrypted | AMI default is 30 GiB; the vLLM image is ~11 GB and the weights ~16 GB |
| Scheduling | ECS capacity provider, managed scaling, **managed draining** | Tasks drive instance count; instances are drained before termination |
| Weights | `weights-sync` init container (boto3) → host folder → vLLM read-only | No internet route (no Hugging Face at runtime); host folder survives task restarts; manifest makes partial copies fail closed |
| Images | vLLM mirrored into ECR (immutable tags), weights-sync built from `services/model-weights-sync` | Tasks can't reach Docker Hub |
| Security | IMDSv2, `ECS_AWSVPC_BLOCK_IMDS`, task role = read one S3 prefix, vLLM `--api-key` from Secrets Manager, ALB reachable only from the gateway SG | Least privilege; the model endpoint isn't open to the whole VPC |
| Deploys | `minimum_healthy_percent = 0`, circuit breaker | One GPU per task: stop old, start new, roll back on failure |

## Schedule

Two pairs of scheduled actions, same time zone and days:

| When (default Asia/Kolkata, MON-FRI) | ECS service (Application Auto Scaling) | Auto Scaling group |
|---|---|---|
| `schedule_start` 08:45 | min = max = `desired_count` | min 0, max `max_instances`, desired `desired_count` |
| `schedule_stop` 20:00 | min = max = 0 (tasks drained) | min = max = desired = 0 (hard cost stop) |

Start ~15 minutes before you need it: instance boot (~2 min), image pull (~3-5 min the first time), weights sync
(~1-3 min for 16 GB), model load (~1-2 min). Outside the window LiteLLM's `private` route falls back to `fast`.
Override for one day: `make gpu-on` / `make gpu-off` (the next scheduled action takes over again).

## First deployment

```bash
make gpu-bootstrap ENV=dev                       # ECR repos + weights bucket only
make gpu-images ENV=dev                          # mirror vllm/vllm-openai:v0.31.0 (~11 GB) + push weights-sync
make gpu-weights ENV=dev HF_MODEL=Qwen/Qwen3-8B  # hf download + aws s3 sync (needs huggingface_hub[cli])
make apply ENV=dev                               # ASG, capacity provider, service, schedule
make gpu-status ENV=dev                          # wait for running = 1
```

**Quota:** new accounts often have 0 vCPU for "Running On-Demand G and VT instances". Request at least 4 (one
g6.xlarge) in Service Quotas before applying, or the ASG can't launch.

## Sizing (24 GB GPU)

| Model | Weights (bf16) | Fits | Notes |
|---|---|---|---|
| Qwen3 8B (default) | ~16 GB | yes, `max_model_len` 8192 | Apache-2.0, no Hugging Face gate |
| 14B class | ~28 GB | needs `--quantization fp8` or an AWQ build | via `vllm_extra_args` |
| 30B+ | — | no | g6.12xlarge (4x L4) with `gpus_per_task = 4` |

If vLLM logs "not enough KV cache memory", lower `max_model_len` or raise `gpu_memory_utilization`.

## Key inputs

`name`, `vpc_id`, `private_subnet_ids`, `endpoint_security_group_id`, `s3_prefix_list_id`, `allowed_security_groups`,
`api_key_secret_arn`, `served_model_name`, `weights_prefix`, `instance_types`, `use_spot`, `max_instances`,
`desired_count`, `vllm_image_tag`, `max_model_len`, `vllm_extra_args`, `schedule_*`.
The VPC needs interface endpoints `ecs`, `ecs-agent`, `ecs-telemetry` (EC2 container instances), plus the ECR,
logs and Secrets Manager endpoints and the S3 gateway endpoint.

Outputs: `service_url`, `alb_security_group_id`, `weights_s3_uri`, ECR URLs, cluster/service/ASG names, `schedule`.
