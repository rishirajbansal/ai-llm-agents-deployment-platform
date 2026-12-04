variable "name" {
  description = "Name prefix (max 24 characters: ALB and target group names are limited to 32)."
  type        = string

  validation {
    condition     = length(var.name) <= 24
    error_message = "name must be 24 characters or fewer."
  }
}

# ---------------------------------------------------------------------------
# Network
# ---------------------------------------------------------------------------

variable "vpc_id" {
  description = "VPC ID."
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnets for the GPU instances, tasks and the internal ALB (spread across AZs for GPU capacity)."
  type        = list(string)
}

variable "endpoint_security_group_id" {
  description = "Security group of the interface VPC endpoints (ecs, ecs-agent, ecs-telemetry, ecr.*, logs, secretsmanager are required)."
  type        = string
}

variable "s3_prefix_list_id" {
  description = "Prefix list of the S3 gateway endpoint (ECR image layers and model weights)."
  type        = string
}

variable "allowed_security_groups" {
  description = "Map of label => security group ID allowed to call the internal ALB, e.g. { gateway = <gateway task SG> }."
  type        = map(string)
  default     = {}
}

variable "allowed_client_cidrs" {
  description = "Extra CIDRs allowed to call the internal ALB (keep empty to allow only the gateway)."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# Instances
# ---------------------------------------------------------------------------

variable "instance_types" {
  description = "GPU instance types, in order of preference. Same GPU memory keeps the vLLM settings valid on all of them (g6.xlarge: 1x L4 24 GB, g5.xlarge: 1x A10G 24 GB)."
  type        = list(string)
  default     = ["g6.xlarge", "g5.xlarge"]
}

variable "use_spot" {
  description = "Use Spot instances (around 60-70% cheaper, can be interrupted with 2 minutes notice; ECS drains the task)."
  type        = bool
  default     = false
}

variable "max_instances" {
  description = "Maximum GPU instances during working hours."
  type        = number
  default     = 1
}

variable "ami_ssm_parameter" {
  description = "SSM parameter holding the ECS GPU-optimized AMI ID."
  type        = string
  default     = "/aws/service/ecs/optimized-ami/amazon-linux-2023/gpu/recommended/image_id"
}

variable "root_volume_size" {
  description = "Root EBS volume (GiB). Holds Docker images (vLLM is ~11 GB) and the model weights; the AMI default of 30 GiB is too small."
  type        = number
  default     = 200
}

# ---------------------------------------------------------------------------
# Model and vLLM
# ---------------------------------------------------------------------------

variable "served_model_name" {
  description = "Model name clients send (LiteLLM: hosted_vllm/<served_model_name>)."
  type        = string
  default     = "qwen3-8b"
}

variable "weights_bucket_name" {
  description = "Existing S3 bucket with the weights. Null creates a private, encrypted bucket."
  type        = string
  default     = null
}

variable "weights_prefix" {
  description = "S3 prefix of the Hugging Face model folder (config.json, *.safetensors, tokenizer files)."
  type        = string
  default     = "models/qwen3-8b"
}

variable "vllm_image" {
  description = "Full vLLM image URI. Null uses the module's ECR mirror with vllm_image_tag (tasks have no internet route, so Docker Hub is not reachable)."
  type        = string
  default     = null
}

variable "vllm_image_tag" {
  description = "Tag of vllm/vllm-openai mirrored into ECR (make gpu-images)."
  type        = string
  default     = "v0.31.0"
}

variable "weights_sync_image_tag" {
  description = "Tag of the weights-sync image (services/model-weights-sync) in the module's ECR repository."
  type        = string
  default     = "latest"
}

variable "max_model_len" {
  description = "Context length. Lower it if vLLM reports not enough KV cache memory."
  type        = number
  default     = 8192
}

variable "gpu_memory_utilization" {
  description = "Fraction of GPU memory vLLM may use (weights + KV cache)."
  type        = number
  default     = 0.90
}

variable "gpus_per_task" {
  description = "GPUs reserved per task (also passed as --tensor-parallel-size)."
  type        = number
  default     = 1
}

variable "container_memory_reservation" {
  description = "Soft memory reservation for the vLLM container (MiB). g6.xlarge / g5.xlarge have 16 GiB."
  type        = number
  default     = 12288
}

variable "shm_size_mib" {
  description = "Shared memory for the vLLM container (MiB). awsvpc can't use --ipc=host."
  type        = number
  default     = 4096
}

variable "vllm_extra_args" {
  description = "Extra vLLM engine arguments, e.g. [\"--enable-prefix-caching\"] or [\"--quantization\", \"fp8\"]."
  type        = list(string)
  default     = []
}

variable "api_key_secret_arn" {
  description = "Secrets Manager secret (plain string) used as VLLM_API_KEY; clients must send it as a Bearer token."
  type        = string
}

variable "desired_count" {
  description = "vLLM tasks during working hours (one per GPU instance)."
  type        = number
  default     = 1
}

# ---------------------------------------------------------------------------
# Schedule
# ---------------------------------------------------------------------------

variable "schedule_enabled" {
  description = "Scale the service and the Auto Scaling group to zero outside working hours."
  type        = bool
  default     = true
}

variable "schedule_timezone" {
  description = "IANA time zone for the schedule."
  type        = string
  default     = "Asia/Kolkata"
}

variable "schedule_start" {
  description = "Start time HH:MM. Start ~15 minutes before you need it: instance boot, 11 GB image pull, weights sync and model load."
  type        = string
  default     = "08:45"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.schedule_start))
    error_message = "schedule_start must be HH:MM (24h)."
  }
}

variable "schedule_stop" {
  description = "Stop time HH:MM."
  type        = string
  default     = "20:00"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.schedule_stop))
    error_message = "schedule_stop must be HH:MM (24h)."
  }
}

variable "schedule_days" {
  description = "Working days, e.g. [\"MON\", \"TUE\", \"WED\", \"THU\", \"FRI\"]."
  type        = list(string)
  default     = ["MON", "TUE", "WED", "THU", "FRI"]

  validation {
    condition     = length(var.schedule_days) > 0 && alltrue([for d in var.schedule_days : contains(["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"], d)])
    error_message = "schedule_days must be a non-empty list of SUN, MON, TUE, WED, THU, FRI, SAT."
  }
}

# ---------------------------------------------------------------------------
# Misc
# ---------------------------------------------------------------------------

variable "alb_idle_timeout" {
  description = "ALB idle timeout (s); must exceed the longest pause in a streamed response."
  type        = number
  default     = 300
}

variable "log_retention_days" {
  description = "CloudWatch log retention."
  type        = number
  default     = 14
}

variable "ecr_force_delete" {
  description = "Allow destroy to delete the ECR repositories with images inside (dev)."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}
