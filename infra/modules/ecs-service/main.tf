data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  region    = data.aws_region.current.region
  account   = data.aws_caller_identity.current.account_id
  partition = data.aws_partition.current.partition

  container_name = var.container_name
  container_port = var.container_port
  image          = coalesce(var.container_image, "${aws_ecr_repository.this.repository_url}:${var.image_tag}")

  # Every Bedrock model / inference profile the task may invoke: the app's primary model_id plus model_ids
  # (e.g. all models behind the LiteLLM gateway's aliases).
  all_model_ids = distinct(compact(concat([var.model_id], var.model_ids)))

  # Cross-region inference profiles start with a geography prefix (us., eu., apac., global., ...).
  # Invoking a profile needs permission on the profile AND on the underlying model in every region it routes to.
  bedrock_resource_arns = distinct(concat(
    flatten([
      for id in local.all_model_ids : can(regex("^(us|eu|apac|global|us-gov|jp|au|ca|in)\\.", id)) ? [
        "arn:${local.partition}:bedrock:${local.region}:${local.account}:inference-profile/${id}",
        "arn:${local.partition}:bedrock:*::foundation-model/${regex("^[a-z-]+\\.(.+)$", id)[0]}",
        ] : [
        "arn:${local.partition}:bedrock:${local.region}::foundation-model/${id}",
      ]
    ]),
    var.additional_model_arns,
  ))

  # Env vars the services/api app expects; other images (e.g. LiteLLM) turn them off.
  app_environment = var.inject_app_environment ? {
    MODEL_ID         = var.model_id == null ? "" : var.model_id
    SYSTEM_PROMPT    = var.system_prompt
    MAX_TOKENS       = tostring(var.max_tokens)
    MAX_TOKENS_LIMIT = tostring(var.max_tokens_limit)
    LOG_LEVEL        = var.log_level
  } : {}
  tracing = var.otel_collector_image != null && var.otel_collector_image != ""
  # The app sends spans to the collector sidecar; values in var.environment win (e.g. another service name).
  container_environment = merge(
    local.tracing ? { OTEL_EXPORTER_OTLP_ENDPOINT = "http://127.0.0.1:4318", OTEL_SERVICE_NAME = var.name } : {},
    local.app_environment, var.environment, { AWS_REGION = local.region },
  )

  # ADOT collector: OTLP in (localhost only), X-Ray out through the VPC endpoint (no internet needed).
  otel_config = yamlencode({
    extensions = { health_check = { endpoint = "127.0.0.1:13133" } }
    receivers = { otlp = { protocols = {
      grpc = { endpoint = "127.0.0.1:4317" }
      http = { endpoint = "127.0.0.1:4318" }
    } } }
    processors = {
      memory_limiter    = { check_interval = "1s", limit_mib = 100 }
      resourcedetection = { detectors = ["env", "ecs"], timeout = "2s", override = false }
      batch             = { timeout = "1s", send_batch_size = 50 }
    }
    exporters = { awsxray = { region = local.region, indexed_attributes = var.otel_indexed_attributes } }
    service = {
      extensions = ["health_check"]
      pipelines  = { traces = { receivers = ["otlp"], processors = ["memory_limiter", "resourcedetection", "batch"], exporters = ["awsxray"] } }
      telemetry  = { logs = { level = "warn" } }
    }
  })

  otel_container = {
    name              = "otel-collector"
    image             = var.otel_collector_image
    essential         = false # the app keeps serving if the collector stops; spans are dropped meanwhile
    memoryReservation = 64
    environment       = [{ name = "AOT_CONFIG_CONTENT", value = local.otel_config }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.this.name
        awslogs-region        = local.region
        awslogs-stream-prefix = "otel"
      }
    }
  }

  health_check_command = coalesce(var.container_health_check_command, [
    "CMD", "python", "-c",
    "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:${local.container_port}${var.health_check_path}', timeout=3).status == 200 else 1)",
  ])

  https      = var.certificate_arn != null
  blue_green = var.deployment_strategy == "BLUE_GREEN"
  # try(): `make tf-outputs` (refresh-only apply) evaluates this before the listener exists
  listener_arn  = try(local.https ? aws_lb_listener.https[0].arn : aws_lb_listener.http[0].arn, null)
  listener_port = local.https ? 443 : 80

  tags = merge(var.tags, { "terraform-module" = "ecs-service" })
}

################################################################################
# ECR repository
################################################################################

resource "aws_ecr_repository" "this" {
  name                 = var.name
  image_tag_mutability = "MUTABLE" # use git-SHA tags in CI; "latest" is for manual pushes while learning
  force_delete         = var.ecr_force_delete

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = local.tags
}

resource "aws_ecr_lifecycle_policy" "this" {
  repository = aws_ecr_repository.this.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the 20 most recent images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 20
      }
      action = { type = "expire" }
    }]
  })
}

################################################################################
# Logs
################################################################################

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.log_kms_key_arn
  tags              = local.tags
}

################################################################################
# IAM
################################################################################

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

# Execution role: used by ECS itself to pull the image, write logs and inject secrets.
resource "aws_iam_role" "execution" {
  name_prefix        = "${var.name}-exec-"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secrets" {
  count = length(var.secrets) > 0 ? 1 : 0

  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = values(var.secrets)
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  count  = length(var.secrets) > 0 ? 1 : 0
  name   = "read-secrets"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secrets[0].json
}

# Task role: what the application code itself may do. Only invoke the chosen model(s).
resource "aws_iam_role" "task" {
  name_prefix        = "${var.name}-task-"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
  tags               = local.tags
}

data "aws_iam_policy_document" "task" {
  dynamic "statement" {
    for_each = var.bedrock_access ? [1] : []
    content {
      sid = "InvokeSelectedModels"
      actions = [
        "bedrock:InvokeModel",                   # Converse
        "bedrock:InvokeModelWithResponseStream", # ConverseStream
      ]
      resources = local.bedrock_resource_arns
    }
  }

  dynamic "statement" {
    for_each = local.tracing ? [1] : []
    content {
      sid = "XRayFromCollector" # ADOT collector sidecar -> X-Ray
      actions = [
        "xray:PutTraceSegments",
        "xray:PutTelemetryRecords",
        "xray:GetSamplingRules",
        "xray:GetSamplingTargets",
        "xray:GetSamplingStatisticSummaries",
      ]
      resources = ["*"]
    }
  }

  dynamic "statement" {
    for_each = var.enable_execute_command ? [1] : []
    content {
      sid = "EcsExec"
      actions = [
        "ssmmessages:CreateControlChannel",
        "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel",
        "ssmmessages:OpenDataChannel",
      ]
      resources = ["*"]
    }
  }
}

resource "aws_iam_role_policy" "task" {
  name   = "app"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task.json

  lifecycle {
    precondition {
      condition     = !var.bedrock_access || length(local.bedrock_resource_arns) > 0
      error_message = "Set model_id, model_ids or additional_model_arns (or bedrock_access = false): the task must be allowed to invoke at least one model."
    }
  }
}

resource "aws_iam_role_policy" "task_additional" {
  for_each = var.additional_task_policies

  name   = each.key
  role   = aws_iam_role.task.id
  policy = each.value
}

################################################################################
# Security groups
################################################################################

resource "aws_security_group" "alb" {
  name        = "${var.name}-alb"
  description = "Internal ALB for ${var.name}"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-alb" })
}

# Phase 5: clients identified by security group (e.g. the API Gateway VPC link) instead of CIDRs.
resource "aws_vpc_security_group_ingress_rule" "alb_listener_sg" {
  for_each = var.allowed_client_security_groups

  security_group_id            = aws_security_group.alb.id
  description                  = "Client ${each.key} to the listener"
  ip_protocol                  = "tcp"
  from_port                    = local.listener_port
  to_port                      = local.listener_port
  referenced_security_group_id = each.value
}

resource "aws_vpc_security_group_ingress_rule" "alb_listener" {
  for_each = toset(var.allowed_client_cidrs)

  security_group_id = aws_security_group.alb.id
  description       = "Clients to the listener"
  ip_protocol       = "tcp"
  from_port         = local.listener_port
  to_port           = local.listener_port
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_ingress_rule" "alb_http_redirect" {
  for_each = local.https ? toset(var.allowed_client_cidrs) : toset([])

  security_group_id = aws_security_group.alb.id
  description       = "HTTP, redirected to HTTPS"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = each.value
}

resource "aws_vpc_security_group_egress_rule" "alb_to_tasks" {
  security_group_id            = aws_security_group.alb.id
  description                  = "ALB to tasks"
  ip_protocol                  = "tcp"
  from_port                    = local.container_port
  to_port                      = local.container_port
  referenced_security_group_id = aws_security_group.tasks.id
}

resource "aws_security_group" "tasks" {
  name        = "${var.name}-tasks"
  description = "ECS tasks for ${var.name}"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-tasks" })
}

resource "aws_vpc_security_group_ingress_rule" "tasks_from_alb" {
  security_group_id            = aws_security_group.tasks.id
  description                  = "From the ALB only"
  ip_protocol                  = "tcp"
  from_port                    = local.container_port
  to_port                      = local.container_port
  referenced_security_group_id = aws_security_group.alb.id
}

# Tasks may talk only to the VPC endpoints (Bedrock, ECR, logs, secrets) and S3 - nothing else.
resource "aws_vpc_security_group_egress_rule" "tasks_to_endpoints" {
  security_group_id            = aws_security_group.tasks.id
  description                  = "HTTPS to interface VPC endpoints"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = var.endpoint_security_group_id
}

resource "aws_vpc_security_group_egress_rule" "tasks_to_s3" {
  security_group_id = aws_security_group.tasks.id
  description       = "HTTPS to S3 gateway endpoint (ECR image layers)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = var.s3_prefix_list_id
}

resource "aws_vpc_security_group_egress_rule" "tasks_to_internet" {
  count = var.allow_internet_egress ? 1 : 0

  security_group_id = aws_security_group.tasks.id
  description       = "HTTPS to the internet via NAT"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

# Let the tasks into the endpoint security group (owned by the network module).
resource "aws_vpc_security_group_ingress_rule" "endpoints_from_tasks" {
  security_group_id            = var.endpoint_security_group_id
  description                  = "HTTPS from ${var.name} tasks"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = aws_security_group.tasks.id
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
  enable_deletion_protection = var.deletion_protection

  tags = local.tags
}

resource "aws_lb_target_group" "this" {
  name                 = "${var.name}-tg"
  port                 = local.container_port
  protocol             = "HTTP"
  target_type          = "ip" # required for Fargate (awsvpc)
  vpc_id               = var.vpc_id
  deregistration_delay = var.deregistration_delay

  health_check {
    path                = var.health_check_path
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = local.tags
}

resource "aws_lb_listener" "http" {
  count = local.https ? 0 : 1

  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

resource "aws_lb_listener" "https" {
  count = local.https ? 1 : 0

  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

resource "aws_lb_listener" "http_redirect" {
  count = local.https ? 1 : 0

  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}

################################################################################
# Blue/green (deployment_strategy = BLUE_GREEN): a second target group and a listener rule ECS moves between them
################################################################################

resource "aws_lb_target_group" "green" {
  count = local.blue_green ? 1 : 0

  name                 = "${var.name}-tg-g"
  port                 = local.container_port
  protocol             = "HTTP"
  target_type          = "ip"
  vpc_id               = var.vpc_id
  deregistration_delay = var.deregistration_delay

  health_check {
    path                = var.health_check_path
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = local.tags
}

# All production traffic goes through this rule (the listener's default action is never reached). ECS rewrites
# its weights during each deployment, so Terraform only creates it and then leaves the action alone.
resource "aws_lb_listener_rule" "production" {
  count = local.blue_green ? 1 : 0

  listener_arn = local.listener_arn
  priority     = 1

  action {
    type = "forward"
    forward {
      target_group {
        arn    = aws_lb_target_group.this.arn
        weight = 100
      }
      target_group {
        arn    = aws_lb_target_group.green[0].arn
        weight = 0
      }
    }
  }

  condition {
    path_pattern {
      values = ["/*"]
    }
  }

  lifecycle {
    ignore_changes = [action] # owned by ECS after creation
  }

  tags = local.tags
}

data "aws_iam_policy_document" "ecs_infra_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs.amazonaws.com"]
    }
  }
}

# Lets ECS shift the listener rule and register tasks in either target group.
resource "aws_iam_role" "ecs_infra" {
  count              = local.blue_green ? 1 : 0
  name               = "${var.name}-ecs-bluegreen"
  assume_role_policy = data.aws_iam_policy_document.ecs_infra_assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "ecs_infra" {
  count      = local.blue_green ? 1 : 0
  role       = aws_iam_role.ecs_infra[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonECSInfrastructureRolePolicyForLoadBalancers"
}

################################################################################
# ECS cluster, task definition and service
################################################################################

resource "aws_ecs_cluster" "this" {
  name = var.name

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  tags = local.tags
}

resource "aws_ecs_task_definition" "this" {
  family                   = var.name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  volume {
    name = "tmp" # writable scratch space; the root filesystem is read-only
  }

  container_definitions = jsonencode(concat([merge({
    name      = local.container_name
    image     = local.image
    essential = true
    # ECS Exec's agent needs a writable root filesystem, so lock it down only when Exec is off.
    readonlyRootFilesystem = var.readonly_root_filesystem && !var.enable_execute_command
    stopTimeout            = 120 # give in-flight streams time to finish on deploy/scale-in

    portMappings = [{
      containerPort = local.container_port
      protocol      = "tcp"
    }]

    environment = [for k in sort(keys(local.container_environment)) : { name = k, value = local.container_environment[k] }]

    secrets = [for k, v in var.secrets : { name = k, valueFrom = v }]

    mountPoints = [{
      sourceVolume  = "tmp"
      containerPath = "/tmp"
      readOnly      = false
    }]

    linuxParameters = {
      initProcessEnabled = true # recommended for ECS Exec
    }

    healthCheck = {
      command     = local.health_check_command
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = var.health_check_start_period
    }

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.this.name
        awslogs-region        = local.region
        awslogs-stream-prefix = local.container_name
      }
    }
  }, var.container_command == null ? {} : { command = var.container_command })], local.tracing ? [local.otel_container] : []))

  tags = local.tags
}

resource "aws_ecs_service" "this" {
  name                   = var.name
  cluster                = aws_ecs_cluster.this.id
  task_definition        = aws_ecs_task_definition.this.arn
  desired_count          = var.desired_count
  launch_type            = "FARGATE"
  platform_version       = "LATEST"
  enable_execute_command = var.enable_execute_command
  propagate_tags         = "SERVICE"

  health_check_grace_period_seconds  = var.health_check_grace_period
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true # failed deploys roll back automatically
  }

  deployment_configuration {
    strategy             = var.deployment_strategy
    bake_time_in_minutes = local.blue_green ? var.bake_time_minutes : null
  }

  # Roll back when one of these alarms fires during the deployment (and, for BLUE_GREEN, the bake time).
  dynamic "alarms" {
    for_each = length(var.deployment_alarm_names) > 0 ? [1] : []
    content {
      alarm_names = var.deployment_alarm_names
      enable      = true
      rollback    = true
    }
  }

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [aws_security_group.tasks.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = local.container_name
    container_port   = local.container_port

    dynamic "advanced_configuration" {
      for_each = local.blue_green ? [1] : []
      content {
        alternate_target_group_arn = aws_lb_target_group.green[0].arn
        production_listener_rule   = aws_lb_listener_rule.production[0].arn
        role_arn                   = aws_iam_role.ecs_infra[0].arn
      }
    }
  }

  lifecycle {
    ignore_changes = [desired_count] # owned by autoscaling after creation
  }

  # the role policy too: without it a destroy can remove the policy first and leave the service stuck draining
  depends_on = [aws_lb_listener.http, aws_lb_listener.https, aws_iam_role_policy_attachment.ecs_infra]

  tags = local.tags
}

################################################################################
# Autoscaling
################################################################################

resource "aws_appautoscaling_target" "this" {
  service_namespace  = "ecs"
  resource_id        = "service/${aws_ecs_cluster.this.name}/${aws_ecs_service.this.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  min_capacity       = var.min_capacity
  max_capacity       = var.max_capacity
}

resource "aws_appautoscaling_policy" "cpu" {
  name               = "${var.name}-cpu"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  resource_id        = aws_appautoscaling_target.this.resource_id
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension

  target_tracking_scaling_policy_configuration {
    target_value       = var.target_cpu_utilization
    scale_in_cooldown  = var.scale_in_cooldown
    scale_out_cooldown = var.scale_out_cooldown

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }
  }
}

# Requests per target exist per target group; with BLUE_GREEN the active one alternates, so scale on CPU only.
resource "aws_appautoscaling_policy" "requests" {
  count = local.blue_green ? 0 : 1

  name               = "${var.name}-requests"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.this.service_namespace
  resource_id        = aws_appautoscaling_target.this.resource_id
  scalable_dimension = aws_appautoscaling_target.this.scalable_dimension

  target_tracking_scaling_policy_configuration {
    target_value       = var.target_requests_per_task
    scale_in_cooldown  = var.scale_in_cooldown
    scale_out_cooldown = var.scale_out_cooldown

    predefined_metric_specification {
      predefined_metric_type = "ALBRequestCountPerTarget"
      resource_label         = "${aws_lb.this.arn_suffix}/${aws_lb_target_group.this.arn_suffix}"
    }
  }
}
