# RAG ingestion: S3 upload -> Lambda (chunk, embed with Titan v2) -> pgvector on the Phase 2 RDS instance.
#
#   s3://<bucket>/<any key>.{md,txt,html,pdf}  --ObjectCreated-->  Lambda  --InvokeModel-->  Bedrock (VPC endpoint)
#                                              --ObjectRemoved-->         --SQL---------->  RDS (doc_chunks)
#
# The function runs in the private subnets (the database has no public route) and reaches S3, Bedrock and
# Secrets Manager through the VPC endpoints from Phase 1, so no NAT gateway is needed.

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  tags         = merge(var.tags, { "terraform-module" = "rag-ingestion" })
  package_hash = fileexists(var.package_path) ? filebase64sha256(var.package_path) : null
}

################################################################################
# Documents bucket
################################################################################

resource "aws_s3_bucket" "docs" {
  bucket_prefix = "${var.name}-docs-"
  force_destroy = var.force_destroy_bucket
  tags          = local.tags
}

resource "aws_s3_bucket_public_access_block" "docs" {
  bucket                  = aws_s3_bucket.docs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "docs" {
  bucket = aws_s3_bucket.docs.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "docs" {
  bucket = aws_s3_bucket.docs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.kms_key_arn == null ? "AES256" : "aws:kms"
      kms_master_key_id = var.kms_key_arn
    }
    bucket_key_enabled = var.kms_key_arn != null
  }
}

data "aws_iam_policy_document" "docs_tls_only" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.docs.arn, "${aws_s3_bucket.docs.arn}/*"]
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

resource "aws_s3_bucket_policy" "docs" {
  bucket     = aws_s3_bucket.docs.id
  policy     = data.aws_iam_policy_document.docs_tls_only.json
  depends_on = [aws_s3_bucket_public_access_block.docs]
}

################################################################################
# Function
################################################################################

resource "aws_cloudwatch_log_group" "this" {
  name              = "/aws/lambda/${var.name}"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
  tags              = local.tags
}

resource "aws_security_group" "this" {
  name_prefix = "${var.name}-"
  description = "RAG ingestion Lambda"
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${var.name}-ingestion" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_egress_rule" "to_endpoints" {
  security_group_id            = aws_security_group.this.id
  description                  = "HTTPS to interface VPC endpoints (Bedrock, Secrets Manager)"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  referenced_security_group_id = var.endpoint_security_group_id
}

resource "aws_vpc_security_group_egress_rule" "to_s3" {
  security_group_id = aws_security_group.this.id
  description       = "HTTPS to the S3 gateway endpoint"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = var.s3_prefix_list_id
}

resource "aws_vpc_security_group_egress_rule" "to_db" {
  security_group_id            = aws_security_group.this.id
  description                  = "PostgreSQL"
  ip_protocol                  = "tcp"
  from_port                    = var.database.port
  to_port                      = var.database.port
  referenced_security_group_id = var.database.security_group_id
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  name_prefix        = "${var.name}-"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "xray" {
  count = var.tracing_mode == "Active" ? 1 : 0

  role       = aws_iam_role.this.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

# ENI management for VPC functions
resource "aws_iam_role_policy_attachment" "vpc" {
  role       = aws_iam_role.this.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

data "aws_iam_policy_document" "this" {
  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.this.arn}:*"]
  }
  statement {
    sid       = "ReadDocs"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.docs.arn}/*"]
  }
  statement {
    sid       = "Embed"
    actions   = ["bedrock:InvokeModel"]
    resources = ["arn:${data.aws_partition.current.partition}:bedrock:${data.aws_region.current.region}::foundation-model/${var.embedding_model_id}"]
  }
  statement {
    sid       = "DbLoginAsRagWriter"
    actions   = ["rds-db:connect"]
    resources = ["arn:${data.aws_partition.current.partition}:rds-db:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:dbuser:${var.database.resource_id}/rag_writer"]
  }
}

resource "aws_iam_role_policy" "this" {
  name   = "ingestion"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.this.json
}

resource "aws_lambda_function" "this" {
  function_name    = var.name
  description      = "Chunks documents from S3, embeds them with Titan v2 and stores them in pgvector"
  role             = aws_iam_role.this.arn
  runtime          = "python3.13"
  architectures    = ["arm64"] # the package is built with arm64 wheels (make ingestion-package)
  handler          = "handler.lambda_handler"
  filename         = var.package_path
  source_code_hash = local.package_hash
  memory_size      = 1024 # PDF parsing; more memory also means more CPU
  timeout          = 300

  # Phase 7: X-Ray segment per invocation; the caller's trace header (agent botocore span) makes it a child
  tracing_config {
    mode = var.tracing_mode
  }
  # Caps DB connections and the Bedrock request rate during bulk uploads. Off by default: accounts with
  # the starter Lambda limit (10) can't reserve any concurrency.
  reserved_concurrent_executions = var.reserved_concurrency

  vpc_config {
    subnet_ids         = var.subnet_ids
    security_group_ids = [aws_security_group.this.id]
  }

  environment {
    variables = {
      DATABASE_HOST        = var.database.host
      DATABASE_PORT        = tostring(var.database.port)
      DATABASE_USER        = "rag_writer" # least-privilege user created by the bootstrap function
      DATABASE_IAM_AUTH    = "true"       # IAM auth token, no password
      DATABASE_SSLMODE     = "require"
      RAG_DB_NAME          = var.rag_db_name
      EMBEDDING_MODEL_ID   = var.embedding_model_id
      EMBEDDING_DIMENSIONS = tostring(var.embedding_dimensions)
      CHUNK_CHARS          = tostring(var.chunk_chars)
      CHUNK_OVERLAP        = tostring(var.chunk_overlap)
      LOG_LEVEL            = "INFO"
    }
  }

  lifecycle {
    precondition {
      condition     = local.package_hash != null
      error_message = "Lambda package ${var.package_path} not found: run `make ingestion-package` first."
    }
  }

  depends_on = [aws_cloudwatch_log_group.this, aws_iam_role_policy.this, aws_iam_role_policy_attachment.vpc, aws_lambda_invocation.bootstrap]
  tags       = local.tags
}

################################################################################
# Trigger
################################################################################

resource "aws_lambda_permission" "s3" {
  statement_id   = "AllowS3Invoke"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.this.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.docs.arn
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_s3_bucket_notification" "docs" {
  bucket = aws_s3_bucket.docs.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.this.arn
    events              = ["s3:ObjectCreated:*", "s3:ObjectRemoved:*"]
  }

  depends_on = [aws_lambda_permission.s3]
}

################################################################################
# Database bootstrap: databases, schema, least-privilege users (the only holder of the master password)
################################################################################

resource "aws_cloudwatch_log_group" "bootstrap" {
  name              = "/aws/lambda/${var.name}-db-bootstrap"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
  tags              = local.tags
}

resource "aws_iam_role" "bootstrap" {
  name_prefix        = "${var.name}-dbboot-"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = local.tags
}

resource "aws_iam_role_policy_attachment" "bootstrap_vpc" {
  role       = aws_iam_role.bootstrap.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

data "aws_iam_policy_document" "bootstrap" {
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.bootstrap.arn}:*"]
  }
  statement {
    sid       = "MasterPassword"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [var.database.password_secret_arn]
  }
  # The master user signs in with an IAM token once it is in rds_iam: by design with master_iam_auth,
  # or by accident (old bootstrap), in which case the function removes that membership (bootstrap.py).
  statement {
    sid       = "MasterIamRecovery"
    actions   = ["rds-db:connect"]
    resources = ["arn:${data.aws_partition.current.partition}:rds-db:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:dbuser:${var.database.resource_id}/${var.database.user}"]
  }
}

resource "aws_iam_role_policy" "bootstrap" {
  name   = "db-bootstrap"
  role   = aws_iam_role.bootstrap.id
  policy = data.aws_iam_policy_document.bootstrap.json
}

resource "aws_lambda_function" "bootstrap" {
  function_name    = "${var.name}-db-bootstrap"
  description      = "Creates the rag/agent databases, the doc_chunks schema and the IAM-auth Postgres users"
  role             = aws_iam_role.bootstrap.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "bootstrap.lambda_handler"
  filename         = var.package_path
  source_code_hash = local.package_hash
  timeout          = 300 # connects retry for up to ~2.5 min per database on a slow instance

  vpc_config {
    subnet_ids         = var.subnet_ids
    security_group_ids = [aws_security_group.this.id]
  }

  environment {
    variables = {
      DATABASE_HOST                = var.database.host
      DATABASE_PORT                = tostring(var.database.port)
      DATABASE_USER                = var.database.user # master user
      DATABASE_PASSWORD_SECRET_ARN = var.database.password_secret_arn
      DATABASE_SSLMODE             = "require"
      RAG_DB_NAME                  = var.rag_db_name
      CHECKPOINT_DB_NAME           = var.checkpoint_db_name
      EMBEDDING_DIMENSIONS         = tostring(var.embedding_dimensions)
      MASTER_IAM_AUTH              = var.master_iam_auth ? "true" : "false"
    }
  }

  depends_on = [aws_cloudwatch_log_group.bootstrap, aws_iam_role_policy.bootstrap, aws_iam_role_policy_attachment.bootstrap_vpc]
  tags       = local.tags
}

# Runs on create and whenever the package changes (the SQL is idempotent).
resource "aws_lambda_invocation" "bootstrap" {
  function_name = aws_lambda_function.bootstrap.function_name
  input         = jsonencode({ package = local.package_hash, master_iam_auth = var.master_iam_auth })

  triggers = {
    package         = local.package_hash
    master_iam_auth = tostring(var.master_iam_auth)
  }
}
