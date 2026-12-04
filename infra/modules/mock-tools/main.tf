# Support tools, Phase 5: one Lambda function per tool, each with its own least-privilege IAM role.
#
#   tool           data it can touch                                            network
#   search_docs    bedrock:InvokeModel (embedding model), rds-db:connect rag_reader   VPC (RDS)
#   get_customer   customers: GetItem, Query by_email                            AWS API only
#   get_orders     orders: Query by_customer                                     AWS API only
#   get_tickets    tickets: Query by_customer                                    AWS API only
#   create_ticket  customers + orders: GetItem; tickets: PutItem (new ids only)  AWS API only
#
# All functions run the same package (services/mock-tools, built by `make tools-package`) with TOOL_NAME
# set; the code refuses any other tool and validates every argument. A seeder function (BatchWriteItem on
# customers/orders only) loads the synthetic data; Terraform invokes it when the data changes.

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  tags         = merge(var.tags, { "terraform-module" = "mock-tools" })
  region       = data.aws_region.current.region
  account      = data.aws_caller_identity.current.account_id
  partition    = data.aws_partition.current.partition
  package_hash = fileexists(var.package_path) ? filebase64sha256(var.package_path) : null

  customers = aws_dynamodb_table.customers.arn
  orders    = aws_dynamodb_table.orders.arn
  tickets   = aws_dynamodb_table.tickets.arn

  tools = {
    search_docs = {
      vpc = true
      statements = [
        { actions = ["bedrock:InvokeModel"], resources = ["arn:${local.partition}:bedrock:${local.region}::foundation-model/${var.embedding_model_id}"] },
        { actions = ["rds-db:connect"], resources = ["arn:${local.partition}:rds-db:${local.region}:${local.account}:dbuser:${var.search.db_resource_id}/rag_reader"] },
      ]
    }
    get_customer = {
      vpc        = false
      statements = [{ actions = ["dynamodb:GetItem", "dynamodb:Query"], resources = [local.customers, "${local.customers}/index/by_email"] }]
    }
    get_orders = {
      vpc        = false
      statements = [{ actions = ["dynamodb:Query"], resources = ["${local.orders}/index/by_customer"] }]
    }
    get_tickets = {
      vpc        = false
      statements = [{ actions = ["dynamodb:Query"], resources = ["${local.tickets}/index/by_customer"] }]
    }
    create_ticket = {
      vpc = false
      statements = [
        { actions = ["dynamodb:GetItem"], resources = [local.customers, local.orders] },
        { actions = ["dynamodb:PutItem"], resources = [local.tickets] }, # code uses attribute_not_exists: insert only
      ]
    }
  }

  common_env = {
    LOG_LEVEL       = "INFO"
    CUSTOMERS_TABLE = aws_dynamodb_table.customers.name
    ORDERS_TABLE    = aws_dynamodb_table.orders.name
    TICKETS_TABLE   = aws_dynamodb_table.tickets.name
  }
  search_env = {
    DATABASE_HOST        = var.search.db_host
    DATABASE_PORT        = tostring(var.search.db_port)
    RAG_DB_USER          = "rag_reader"
    RAG_DB_NAME          = var.search.rag_db_name
    EMBEDDING_MODEL_ID   = var.embedding_model_id
    EMBEDDING_DIMENSIONS = tostring(var.embedding_dimensions)
  }
}

################################################################################
# Data
################################################################################

resource "aws_dynamodb_table" "customers" {
  name         = "${var.name}-customers"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "customer_id"

  attribute {
    name = "customer_id"
    type = "S"
  }
  attribute {
    name = "email"
    type = "S"
  }
  global_secondary_index {
    name            = "by_email"
    projection_type = "ALL"

    key_schema {
      attribute_name = "email"
      key_type       = "HASH"
    }
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = var.kms_key_arn
  }
  tags = local.tags
}

resource "aws_dynamodb_table" "orders" {
  name         = "${var.name}-orders"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "order_id"

  attribute {
    name = "order_id"
    type = "S"
  }
  attribute {
    name = "customer_id"
    type = "S"
  }
  global_secondary_index {
    name            = "by_customer"
    projection_type = "ALL"

    key_schema {
      attribute_name = "customer_id"
      key_type       = "HASH"
    }
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = var.kms_key_arn
  }
  tags = local.tags
}

resource "aws_dynamodb_table" "tickets" {
  name         = "${var.name}-tickets"
  billing_mode = "PAY_PER_REQUEST" # pennies at learning volumes, nothing when idle
  hash_key     = "ticket_id"

  attribute {
    name = "ticket_id"
    type = "S"
  }
  attribute {
    name = "customer_id"
    type = "S"
  }

  global_secondary_index {
    name            = "by_customer"
    projection_type = "ALL"

    key_schema {
      attribute_name = "customer_id"
      key_type       = "HASH"
    }
  }

  # Customer-managed key (Phase 5). The AWS managed key alias/aws/dynamodb is not used: it was unusable
  # in this account (see docs/runbooks/troubleshooting.md).
  server_side_encryption {
    enabled     = true
    kms_key_arn = var.kms_key_arn
  }
  point_in_time_recovery {
    enabled = false # mock data
  }

  tags = local.tags
}

################################################################################
# IAM: one role per tool (+ the seeder)
################################################################################

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "tool" {
  for_each = local.tools

  name_prefix        = "${var.name}-${replace(each.key, "_", "-")}-"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = merge(local.tags, { tool = each.key })
}

data "aws_iam_policy_document" "tool" {
  for_each = local.tools

  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${try(aws_cloudwatch_log_group.tool[each.key].arn, "arn:aws:logs:::log-group:pending")}:*"] # try(): refresh-only apply before the log group exists
  }

  dynamic "statement" {
    for_each = each.value.statements
    content {
      actions   = statement.value.actions
      resources = statement.value.resources
    }
  }
}

resource "aws_iam_role_policy" "tool" {
  for_each = local.tools

  name   = "tool-${replace(each.key, "_", "-")}"
  role   = aws_iam_role.tool[each.key].id
  policy = data.aws_iam_policy_document.tool[each.key].json
}

resource "aws_iam_role_policy_attachment" "vpc" {
  for_each = { for k, v in local.tools : k => v if v.vpc }

  role       = aws_iam_role.tool[each.key].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "xray" {
  for_each = var.tracing_mode == "Active" ? local.tools : {}

  role       = aws_iam_role.tool[each.key].name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

################################################################################
# Functions
################################################################################

resource "aws_cloudwatch_log_group" "tool" {
  for_each = local.tools

  name              = "/aws/lambda/${var.name}-${replace(each.key, "_", "-")}"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
  tags              = local.tags
}

resource "aws_security_group" "search" {
  name_prefix = "${var.name}-search-docs-"
  description = "search_docs tool Lambda"
  vpc_id      = var.search.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-search-docs" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_egress_rule" "search_to_endpoints" {
  security_group_id            = aws_security_group.search.id
  description                  = "HTTPS to VPC endpoints (Bedrock runtime)"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = var.search.endpoint_security_group_id
}

resource "aws_vpc_security_group_egress_rule" "search_to_db" {
  security_group_id            = aws_security_group.search.id
  description                  = "PostgreSQL (rag_reader)"
  ip_protocol                  = "tcp"
  from_port                    = var.search.db_port
  to_port                      = var.search.db_port
  referenced_security_group_id = var.search.db_security_group_id
}

resource "aws_lambda_function" "tool" {
  for_each = local.tools

  function_name    = "${var.name}-${replace(each.key, "_", "-")}"
  description      = "Support tool ${each.key} (own role, validated arguments)"
  role             = aws_iam_role.tool[each.key].arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "handler.lambda_handler"
  filename         = var.package_path
  source_code_hash = local.package_hash
  memory_size      = each.value.vpc ? 512 : 256
  timeout          = each.value.vpc ? 30 : 15

  # Phase 7: X-Ray segment per invocation; the caller's trace header (agent botocore span) makes it a child
  tracing_config {
    mode = var.tracing_mode
  }

  environment {
    variables = merge(local.common_env, { TOOL_NAME = each.key }, each.value.vpc ? local.search_env : {})
  }

  dynamic "vpc_config" {
    for_each = each.value.vpc ? [1] : []
    content {
      subnet_ids         = var.search.subnet_ids
      security_group_ids = [aws_security_group.search.id]
    }
  }

  lifecycle {
    precondition {
      condition     = local.package_hash != null
      error_message = "Lambda package ${var.package_path} not found: run `make tools-package` first."
    }
  }

  depends_on = [aws_cloudwatch_log_group.tool, aws_iam_role_policy.tool, aws_iam_role_policy_attachment.vpc]
  tags       = merge(local.tags, { tool = each.key })
}

################################################################################
# Seeder: synthetic customers and orders -> DynamoDB
################################################################################

resource "aws_iam_role" "seed" {
  name_prefix        = "${var.name}-seed-"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = local.tags
}

resource "aws_cloudwatch_log_group" "seed" {
  name              = "/aws/lambda/${var.name}-seed"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
  tags              = local.tags
}

data "aws_iam_policy_document" "seed" {
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.seed.arn}:*"]
  }
  statement {
    actions   = ["dynamodb:BatchWriteItem", "dynamodb:PutItem"]
    resources = [local.customers, local.orders]
  }
}

resource "aws_iam_role_policy" "seed" {
  name   = "seed"
  role   = aws_iam_role.seed.id
  policy = data.aws_iam_policy_document.seed.json
}

resource "aws_lambda_function" "seed" {
  function_name    = "${var.name}-seed"
  description      = "Loads synthetic customers and orders into DynamoDB"
  role             = aws_iam_role.seed.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "seed.lambda_handler"
  filename         = var.package_path
  source_code_hash = local.package_hash
  timeout          = 60

  environment {
    variables = local.common_env
  }

  depends_on = [aws_cloudwatch_log_group.seed, aws_iam_role_policy.seed]
  tags       = local.tags
}

resource "aws_lambda_invocation" "seed" {
  function_name = aws_lambda_function.seed.function_name
  input         = jsonencode({ data_version = filesha256("${var.source_dir}/mock_tools/data.py") })

  triggers = {
    data = filesha256("${var.source_dir}/mock_tools/data.py")
  }
}
