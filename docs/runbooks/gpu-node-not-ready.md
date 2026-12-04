# Runbook: GPU node not ready (self-hosted vLLM tier)

**Signals:** the `private` alias answers from `fast` (fallback) instead of vLLM; gateway logs show
`APIConnectionError` / 503 for deployment `private`; `make gpu-status` shows 0 running tasks during scheduled
hours; `verify-phase3` fails.
**Severity:** SEV3 (the `private` route falls back to Bedrock), SEV2 if a tenant must not fall back for data
residency reasons (remove the fallback for that case, see step 4).
**Applies when:** `enable_gpu_inference = true` (Phase 3).

The GPU tier is an EC2 Auto Scaling group of `g6.xlarge`/`g5.xlarge` instances in an ECS cluster, one vLLM task per
GPU, weights synced from S3 at start, behind an internal ALB. In dev it runs on weekdays 08:45-20:00
(Asia/Kolkata) and scales to zero outside that window.

```mermaid
flowchart LR
    S["Schedule / make gpu-on"] --> ASG["Auto Scaling group<br/>g6.xlarge / g5.xlarge"]
    ASG --> EC2["Instance boots<br/>ECS GPU AMI"]
    EC2 --> REG["ECS agent registers<br/>(ecs, ecs-agent, ecs-telemetry endpoints)"]
    REG --> PULL["Pull vLLM image ~11 GB<br/>(ECR endpoints)"]
    PULL --> W["weights-sync: S3 → disk ~16 GB"]
    W --> V["vLLM loads model<br/>health check /health"]
    V --> ALB["ALB target healthy → gateway 'private' route"]
```

Typical time from start to serving: **10-15 minutes**. Before that, "not ready" is normal.

## 1. Where in the chain is it stuck? (3 minutes)

```bash
make gpu-status ENV=<env>        # schedule, ASG min/max/desired + instances, ECS desired/running/pending + last event
make gpu-logs ENV=<env>          # vLLM and weights-sync logs
```

| What you see | Stuck at | Go to |
|---|---|---|
| ASG desired 0, outside the schedule | Schedule (expected) | `make gpu-on ENV=<env>` to start now |
| ASG desired 1, no instance, activity: `InsufficientInstanceCapacity` | EC2 capacity in the AZs | 2a |
| Activity: `VcpuLimitExceeded` / "You have requested more vCPU capacity" | G-instance vCPU quota | 2b |
| Instance running, ECS event "unable to place a task… no container instance" | Instance not registered in the cluster | 2c |
| Task PENDING for long, then `CannotPullContainerError` | Image pull | 2d |
| weights-sync errors (`AccessDenied`, `NoSuchKey`) | Weights in S3 | 2e |
| vLLM log `CUDA out of memory` / `max_model_len` / task exits | Model load | 2f |
| Task RUNNING, ALB target unhealthy | Health check too early or vLLM still loading | 2g |

## 2. Fix

**a. No capacity.** GPU capacity is scarce per AZ. The ASG already accepts `g6.xlarge` and `g5.xlarge`; wait and
retry, add an instance type with the same GPU memory, or (dev) switch to Spot with `gpu.use_spot = true`.

**b. vCPU quota.** Service Quotas → EC2 → "Running On-Demand G and VT instances" (or the Spot one): needs ≥ 4 vCPUs
per instance. Request an increase; approval can take hours to days.

**c. ECS registration.** The instance reaches ECS only through the `ecs`, `ecs-agent` and `ecs-telemetry`
endpoints (created when the GPU tier is enabled).
```bash
aws ec2 describe-vpc-endpoints --query 'VpcEndpoints[].ServiceName' | grep ecs
aws ecs list-container-instances --cluster $(terraform -chdir=infra/envs/<env> output -raw gpu_cluster_name)
```
Missing endpoints: `make deploy-phase-3 ENV=<env>`. Registered but no GPU resource: the instance must use the ECS
GPU-optimized AMI (the module reads it from SSM).

**d. Image pull.** The vLLM image is mirrored into ECR (`make gpu-images`); a missing tag means it was never pushed.
Pulls of ~11 GB take minutes; the task's start period allows for it.

**e. Weights.** `aws s3 ls $(terraform -chdir=infra/envs/<env> output -raw gpu_weights_s3_uri)` must list the
model files. Empty: `make gpu-weights ENV=<env>` (downloads from Hugging Face on your machine, uploads to S3).

**f. Model load.** Out of memory on a 24 GB GPU: lower `max_model_len` (8192 today) or
`gpu_memory_utilization` in `module.gpu_inference`, or use a larger GPU instance. Check that the gateway's
`private` model name equals vLLM's `--served-model-name` (`qwen3-8b`; a gateway test enforces it).

**g. Health check.** vLLM answers `/health` only after the model is loaded. If targets flap during start, raise
the health-check grace period in the module rather than shortening the check.

## 3. Mitigate while it's broken

The gateway already sends `private` traffic to `fast` (Bedrock) after retries. If a tenant **must not** leave
your GPUs (data residency), remove the fallback for that case in `gateway/config.yaml`:

```yaml
fallbacks:
  - private: []      # fail instead of sending "private" traffic to Bedrock
```

## 4. Verify

```bash
make gpu-status ENV=<env>        # running = desired
make verify-phase3 ENV=<env>     # GPU tier, weights, schedule, private route + Bedrock vs vLLM comparison
```
In the gateway's `llm_cost` lines, `deployment` for `model_group = private` is the vLLM deployment again, not
the fallback.

## 5. Afterwards
Record how long the tier was unavailable and whether traffic fell back. Repeated capacity failures are a reason to
add instance types, a second region, or Spot with on-demand fallback.
