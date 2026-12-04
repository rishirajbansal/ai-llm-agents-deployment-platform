# ecs-service

ECR repository, ECS Fargate cluster and service, internal ALB, IAM roles, autoscaling and logs for a
containerised HTTP service. Used for `services/api` (FastAPI + Bedrock streaming) and the LiteLLM `gateway`.

See the root README for the design decisions and `infra/platform/main.tf` for a working example.

Key inputs: `name`, `vpc_id`, `private_subnet_ids`, `endpoint_security_group_id`, `s3_prefix_list_id`,
`allowed_client_cidrs`, `model_id`, `image_tag`. See `variables.tf` for the rest.

Generic inputs for non-API images (defaults keep the `services/api` behaviour): `container_name`, `container_port`,
`container_command`, `health_check_path`, `container_health_check_command`, `health_check_start_period`,
`health_check_grace_period`, `readonly_root_filesystem`, `inject_app_environment`, `environment`, `model_ids`
(extra Bedrock models for the task role; `model_id` is optional when this is set).
