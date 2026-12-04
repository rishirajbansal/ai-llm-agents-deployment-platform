data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

data "aws_ssm_parameter" "ami" {
  name = var.ami_ssm_parameter
}

locals {
  region    = data.aws_region.current.region
  account   = data.aws_caller_identity.current.account_id
  partition = data.aws_partition.current.partition

  container_port = 8000
  model_dir      = "/models"
  host_model_dir = "/opt/models/${var.served_model_name}"

  vllm_image = coalesce(var.vllm_image, "${aws_ecr_repository.vllm.repository_url}:${var.vllm_image_tag}")
  sync_image = "${aws_ecr_repository.weights_sync.repository_url}:${var.weights_sync_image_tag}"

  bucket         = var.weights_bucket_name != null ? var.weights_bucket_name : try(aws_s3_bucket.weights[0].id, "pending") # try(): refresh-only apply before the bucket exists
  weights_prefix = trim(var.weights_prefix, "/")
  weights_uri    = "s3://${local.bucket}/${local.weights_prefix}/"

  vllm_args = concat([
    "--model", local.model_dir,
    "--served-model-name", var.served_model_name,
    "--host", "0.0.0.0",
    "--port", tostring(local.container_port),
    "--max-model-len", tostring(var.max_model_len),
    "--gpu-memory-utilization", tostring(var.gpu_memory_utilization),
    "--tensor-parallel-size", tostring(var.gpus_per_task),
  ], var.vllm_extra_args)

  # Schedule: ASG recurrence is Unix cron (0 = Sunday); Application Auto Scaling uses cron(...) with day names.
  day_numbers = { SUN = 0, MON = 1, TUE = 2, WED = 3, THU = 4, FRI = 5, SAT = 6 }
  start       = [for p in split(":", var.schedule_start) : tonumber(p)]
  stop        = [for p in split(":", var.schedule_stop) : tonumber(p)]
  asg_days    = join(",", [for d in var.schedule_days : local.day_numbers[d]])
  aas_days    = join(",", var.schedule_days)

  tags = merge(var.tags, { "terraform-module" = "gpu-inference" })
}

################################################################################
# Model weights bucket
################################################################################

resource "aws_s3_bucket" "weights" {
  count = var.weights_bucket_name == null ? 1 : 0

  bucket_prefix = "${var.name}-weights-"
  force_destroy = var.ecr_force_delete
  tags          = local.tags
}

resource "aws_s3_bucket_public_access_block" "weights" {
  count = var.weights_bucket_name == null ? 1 : 0

  bucket                  = aws_s3_bucket.weights[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "weights" {
  count = var.weights_bucket_name == null ? 1 : 0

  bucket = aws_s3_bucket.weights[0].id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "weights" {
  count = var.weights_bucket_name == null ? 1 : 0

  bucket = aws_s3_bucket.weights[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

data "aws_iam_policy_document" "weights_bucket" {
  count = var.weights_bucket_name == null ? 1 : 0

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [try(aws_s3_bucket.weights[0].arn, "arn:aws:s3:::pending"), "${try(aws_s3_bucket.weights[0].arn, "arn:aws:s3:::pending")}/*"] # try(): refresh-only apply before the bucket exists
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "weights" {
  count = var.weights_bucket_name == null ? 1 : 0

  bucket     = aws_s3_bucket.weights[0].id
  policy     = data.aws_iam_policy_document.weights_bucket[0].json
  depends_on = [aws_s3_bucket_public_access_block.weights]
}

################################################################################
# ECR: vLLM mirror and weights-sync image
################################################################################

resource "aws_ecr_repository" "vllm" {
  name                 = "${var.name}/vllm-openai"
  image_tag_mutability = "IMMUTABLE" # pinned upstream versions only
  force_delete         = var.ecr_force_delete

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = local.tags
}

resource "aws_ecr_repository" "weights_sync" {
  name                 = "${var.name}/weights-sync"
  image_tag_mutability = "MUTABLE"
  force_delete         = var.ecr_force_delete

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = local.tags
}

resource "aws_ecr_lifecycle_policy" "this" {
  for_each = {
    vllm         = aws_ecr_repository.vllm.name
    weights_sync = aws_ecr_repository.weights_sync.name
  }

  repository = each.value
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the 5 most recent images (vLLM images are ~11 GB each)"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 5 }
      action       = { type = "expire" }
    }]
  })
}

################################################################################
# Logs
################################################################################

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name}"
  retention_in_days = var.log_retention_days
  tags              = local.tags
}

################################################################################
# IAM
################################################################################

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

# Instance role: the ECS agent registers the instance, pulls images and writes container logs.
resource "aws_iam_role" "instance" {
  name_prefix        = "${var.name}-ec2-"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "instance_ecs" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_instance_profile" "instance" {
  name_prefix = "${var.name}-"
  role        = aws_iam_role.instance.name
  tags        = local.tags
}

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:${local.partition}:ecs:${local.region}:${local.account}:*"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name_prefix        = "${var.name}-exec-"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "execution_secrets" {
  name = "read-api-key"
  role = aws_iam_role.execution.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue"]
      Resource = [var.api_key_secret_arn]
    }]
  })
}

# Task role: read the model weights, nothing else. vLLM itself gets no AWS permissions it uses.
resource "aws_iam_role" "task" {
  name_prefix        = "${var.name}-task-"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = local.tags
}

data "aws_iam_policy_document" "task" {
  statement {
    sid       = "ListWeights"
    actions   = ["s3:ListBucket"]
    resources = ["arn:${local.partition}:s3:::${local.bucket}"]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.weights_prefix}/*"]
    }
  }

  statement {
    sid       = "ReadWeights"
    actions   = ["s3:GetObject"]
    resources = ["arn:${local.partition}:s3:::${local.bucket}/${local.weights_prefix}/*"]
  }
}

resource "aws_iam_role_policy" "task" {
  name   = "read-weights"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task.json
}

################################################################################
# Security groups
################################################################################

# Instances (host network): ECS agent, image pulls and log shipping go through the VPC endpoints.
resource "aws_security_group" "instances" {
  name        = "${var.name}-instances"
  description = "GPU container instances for ${var.name}"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-instances" })
}

# Tasks (awsvpc ENIs): vLLM serves the ALB; weights-sync reads S3.
resource "aws_security_group" "tasks" {
  name        = "${var.name}-tasks"
  description = "vLLM tasks for ${var.name}"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-tasks" })
}

resource "aws_security_group" "alb" {
  name        = "${var.name}-alb"
  description = "Internal ALB for ${var.name}"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-alb" })
}

resource "aws_vpc_security_group_egress_rule" "to_endpoints" {
  for_each = {
    instances = aws_security_group.instances.id
    tasks     = aws_security_group.tasks.id
  }

  security_group_id            = each.value
  description                  = "HTTPS to interface VPC endpoints"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = var.endpoint_security_group_id
}

resource "aws_vpc_security_group_egress_rule" "to_s3" {
  for_each = {
    instances = aws_security_group.instances.id
    tasks     = aws_security_group.tasks.id
  }

  security_group_id = each.value
  description       = "HTTPS to the S3 gateway endpoint (image layers, model weights)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = var.s3_prefix_list_id
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_from" {
  for_each = {
    instances = aws_security_group.instances.id
    tasks     = aws_security_group.tasks.id
  }

  security_group_id            = var.endpoint_security_group_id
  description                  = "HTTPS from ${var.name} ${each.key}"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = each.value
}

resource "aws_vpc_security_group_ingress_rule" "tasks_from_alb" {
  security_group_id            = aws_security_group.tasks.id
  description                  = "vLLM from the ALB only"
  ip_protocol                  = "tcp"
  from_port                    = local.container_port
  to_port                      = local.container_port
  referenced_security_group_id = aws_security_group.alb.id
}

resource "aws_vpc_security_group_egress_rule" "alb_to_tasks" {
  security_group_id            = aws_security_group.alb.id
  description                  = "ALB to vLLM tasks"
  ip_protocol                  = "tcp"
  from_port                    = local.container_port
  to_port                      = local.container_port
  referenced_security_group_id = aws_security_group.tasks.id
}

resource "aws_vpc_security_group_ingress_rule" "alb_from_sg" {
  for_each = var.allowed_security_groups

  security_group_id            = aws_security_group.alb.id
  description                  = "HTTP from ${each.key}"
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
  referenced_security_group_id = each.value
}

resource "aws_vpc_security_group_ingress_rule" "alb_from_cidr" {
  for_each = toset(var.allowed_client_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "HTTP from ${each.value}"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = each.value
}

################################################################################
# Internal ALB
################################################################################

resource "aws_lb" "this" {
  name                       = "${var.name}-alb"
  internal                   = true
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.alb.id]
  subnets                    = var.private_subnet_ids
  idle_timeout               = var.alb_idle_timeout
  drop_invalid_header_fields = true
  tags                       = local.tags
}

resource "aws_lb_target_group" "this" {
  name                 = "${var.name}-tg"
  port                 = local.container_port
  protocol             = "HTTP"
  target_type          = "ip"
  vpc_id               = var.vpc_id
  deregistration_delay = 60

  health_check {
    path                = "/health" # vLLM returns 200 once the model is loaded
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = local.tags
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

################################################################################
# GPU instances: launch template, Auto Scaling group, ECS capacity provider
################################################################################

resource "aws_launch_template" "this" {
  name_prefix   = "${var.name}-"
  image_id      = nonsensitive(data.aws_ssm_parameter.ami.value)
  instance_type = var.instance_types[0]

  iam_instance_profile {
    arn = aws_iam_instance_profile.instance.arn
  }

  vpc_security_group_ids = [aws_security_group.instances.id]

  user_data = base64encode(templatefile("${path.module}/user_data.sh.tftpl", {
    cluster_name   = aws_ecs_cluster.this.name
    host_model_dir = local.host_model_dir
  }))

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 2
    http_endpoint               = "enabled"
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = var.root_volume_size
      volume_type           = "gp3"
      iops                  = 3000
      throughput            = 500 # faster image extraction and weight writes
      encrypted             = true
      delete_on_termination = true
    }
  }

  monitoring {
    enabled = true
  }

  tag_specifications {
    resource_type = "instance"
    tags          = merge(local.tags, { Name = "${var.name}-gpu" })
  }

  tag_specifications {
    resource_type = "volume"
    tags          = merge(local.tags, { Name = "${var.name}-gpu" })
  }

  tags = local.tags
}

resource "aws_autoscaling_group" "this" {
  name_prefix               = "${var.name}-"
  vpc_zone_identifier       = var.private_subnet_ids
  min_size                  = 0
  max_size                  = var.max_instances
  desired_capacity          = 0 # ECS managed scaling adds instances when the service needs them
  health_check_type         = "EC2"
  default_instance_warmup   = 300
  wait_for_capacity_timeout = "0"

  mixed_instances_policy {
    instances_distribution {
      on_demand_base_capacity                  = 0
      on_demand_percentage_above_base_capacity = var.use_spot ? 0 : 100
      spot_allocation_strategy                 = "price-capacity-optimized"
    }

    launch_template {
      launch_template_specification {
        launch_template_id = aws_launch_template.this.id
        version            = "$Latest"
      }

      dynamic "override" {
        for_each = var.instance_types
        content {
          instance_type = override.value
        }
      }
    }
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 0 # one GPU instance: replace it, accept a short gap
    }
  }

  tag {
    key                 = "AmazonECSManaged"
    value               = "true"
    propagate_at_launch = true
  }

  dynamic "tag" {
    for_each = local.tags
    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = true
    }
  }

  lifecycle {
    ignore_changes = [desired_capacity] # owned by ECS managed scaling and the schedule
  }
}

resource "aws_ecs_cluster" "this" {
  name = var.name

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = local.tags
}

resource "aws_ecs_capacity_provider" "this" {
  name = var.name

  auto_scaling_group_provider {
    auto_scaling_group_arn         = aws_autoscaling_group.this.arn
    managed_termination_protection = "DISABLED" # the night schedule must be able to remove instances
    managed_draining               = "ENABLED"  # drain tasks before an instance is terminated

    managed_scaling {
      status                    = "ENABLED"
      target_capacity           = 100
      minimum_scaling_step_size = 1
      maximum_scaling_step_size = 1
      instance_warmup_period    = 300
    }
  }

  tags = local.tags
}

resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = [aws_ecs_capacity_provider.this.name]

  default_capacity_provider_strategy {
    capacity_provider = aws_ecs_capacity_provider.this.name
    weight            = 1
  }
}

################################################################################
# Task definition: weights-sync (init) + vLLM
################################################################################

resource "aws_ecs_task_definition" "this" {
  family                   = var.name
  requires_compatibilities = ["EC2"]
  network_mode             = "awsvpc"
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  volume {
    name      = "models"
    host_path = local.host_model_dir
  }

  container_definitions = jsonencode([
    {
      name              = "weights-sync"
      image             = local.sync_image
      essential         = false # init container: runs to completion, then vLLM starts
      memoryReservation = 512
      environment = [
        { name = "SOURCE_URI", value = local.weights_uri },
        { name = "DEST_DIR", value = local.model_dir },
        { name = "AWS_REGION", value = local.region },
        { name = "AWS_DEFAULT_REGION", value = local.region },
      ]
      mountPoints = [{ sourceVolume = "models", containerPath = local.model_dir, readOnly = false }]
      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.this.name
          awslogs-region        = local.region
          awslogs-stream-prefix = "weights-sync"
        }
      }
    },
    {
      name              = "vllm"
      image             = local.vllm_image
      essential         = true
      command           = local.vllm_args
      memoryReservation = var.container_memory_reservation
      stopTimeout       = 120
      dependsOn         = [{ containerName = "weights-sync", condition = "SUCCESS" }]

      resourceRequirements = [{ type = "GPU", value = tostring(var.gpus_per_task) }]
      portMappings         = [{ containerPort = local.container_port, protocol = "tcp" }]
      mountPoints          = [{ sourceVolume = "models", containerPath = local.model_dir, readOnly = true }]

      environment = [
        { name = "HF_HUB_OFFLINE", value = "1" }, # weights are local; never call huggingface.co
        { name = "TRANSFORMERS_OFFLINE", value = "1" },
        { name = "VLLM_NO_USAGE_STATS", value = "1" },
        { name = "DO_NOT_TRACK", value = "1" },
      ]
      secrets = [{ name = "VLLM_API_KEY", valueFrom = var.api_key_secret_arn }]

      linuxParameters = {
        sharedMemorySize   = var.shm_size_mib
        initProcessEnabled = true
      }

      healthCheck = {
        command     = ["CMD-SHELL", "python3 -c \"import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:${local.container_port}/health', timeout=5).status == 200 else 1)\""]
        interval    = 30
        timeout     = 10
        retries     = 5
        startPeriod = 300 # maximum ECS allows; model load can take a few minutes
      }

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.this.name
          awslogs-region        = local.region
          awslogs-stream-prefix = "vllm"
        }
      }
    },
  ])

  tags = local.tags
}

resource "aws_ecs_service" "this" {
  name            = var.name
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.desired_count
  propagate_tags  = "SERVICE"

  capacity_provider_strategy {
    capacity_provider = aws_ecs_capacity_provider.this.name
    weight            = 1
  }

  # One GPU per task: stop the old task before starting the new one (no room for both).
  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100
  health_check_grace_period_seconds  = 1800 # boot + image pull + weights + model load

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [aws_security_group.tasks.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = "vllm"
    container_port   = local.container_port
  }

  lifecycle {
    ignore_changes = [desired_count] # owned by the schedule
  }

  depends_on = [aws_lb_listener.http, aws_ecs_cluster_capacity_providers.this]

  tags = local.tags
}

################################################################################
# Working-hours schedule: service to 0 (no pending tasks at night) and ASG max to 0 (hard cost stop)
################################################################################

resource "aws_appautoscaling_target" "service" {
  service_namespace  = "ecs"
  resource_id        = "service/${aws_ecs_cluster.this.name}/${aws_ecs_service.this.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  min_capacity       = var.schedule_enabled ? 0 : var.desired_count
  max_capacity       = var.desired_count

  lifecycle {
    ignore_changes = [min_capacity, max_capacity] # changed by the scheduled actions
  }
}

resource "aws_appautoscaling_scheduled_action" "start" {
  count = var.schedule_enabled ? 1 : 0

  name               = "${var.name}-start"
  service_namespace  = aws_appautoscaling_target.service.service_namespace
  resource_id        = aws_appautoscaling_target.service.resource_id
  scalable_dimension = aws_appautoscaling_target.service.scalable_dimension
  schedule           = "cron(${local.start[1]} ${local.start[0]} ? * ${local.aas_days} *)"
  timezone           = var.schedule_timezone

  scalable_target_action {
    min_capacity = var.desired_count
    max_capacity = var.desired_count
  }
}

resource "aws_appautoscaling_scheduled_action" "stop" {
  count = var.schedule_enabled ? 1 : 0

  name               = "${var.name}-stop"
  service_namespace  = aws_appautoscaling_target.service.service_namespace
  resource_id        = aws_appautoscaling_target.service.resource_id
  scalable_dimension = aws_appautoscaling_target.service.scalable_dimension
  schedule           = "cron(${local.stop[1]} ${local.stop[0]} ? * ${local.aas_days} *)"
  timezone           = var.schedule_timezone

  scalable_target_action {
    min_capacity = 0
    max_capacity = 0
  }

  depends_on = [aws_appautoscaling_scheduled_action.start] # AWS rejects concurrent changes on one target
}

resource "aws_autoscaling_schedule" "start" {
  count = var.schedule_enabled ? 1 : 0

  scheduled_action_name  = "${var.name}-start"
  autoscaling_group_name = aws_autoscaling_group.this.name
  recurrence             = "${local.start[1]} ${local.start[0]} * * ${local.asg_days}"
  time_zone              = var.schedule_timezone
  min_size               = 0
  max_size               = var.max_instances
  desired_capacity       = var.desired_count
}

resource "aws_autoscaling_schedule" "stop" {
  count = var.schedule_enabled ? 1 : 0

  scheduled_action_name  = "${var.name}-stop"
  autoscaling_group_name = aws_autoscaling_group.this.name
  recurrence             = "${local.stop[1]} ${local.stop[0]} * * ${local.asg_days}"
  time_zone              = var.schedule_timezone
  min_size               = 0
  max_size               = 0
  desired_capacity       = 0
}
