variable "name" {
  description = "Name prefix for all resources (e.g. \"llm-platform-dev\")."
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC."
  type        = string
  default     = "10.20.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0))
    error_message = "vpc_cidr must be a valid IPv4 CIDR block."
  }
}

variable "az_count" {
  description = "Number of Availability Zones to spread subnets across (2 is enough for learning; 3 for production)."
  type        = number
  default     = 2

  validation {
    condition     = var.az_count >= 1 && var.az_count <= 6
    error_message = "az_count must be between 1 and 6."
  }
}

variable "private_subnet_cidrs" {
  description = "Optional explicit CIDRs for private subnets (one per AZ). Leave empty to derive /20s from vpc_cidr."
  type        = list(string)
  default     = []
}

variable "public_subnet_cidrs" {
  description = "Optional explicit CIDRs for public subnets (one per AZ). Leave empty to derive /24s from vpc_cidr."
  type        = list(string)
  default     = []
}

variable "create_public_subnets" {
  description = "Create public subnets and an Internet Gateway (needed for a public ALB or NAT gateways)."
  type        = bool
  default     = true
}

variable "nat_gateway_mode" {
  description = <<-EOT
    Outbound internet for private subnets:
      "none"   - no NAT; private workloads reach AWS only through VPC endpoints (cheapest, most locked down)
      "single" - one NAT gateway shared by all AZs (cheap, not AZ-resilient)
      "per_az" - one NAT gateway per AZ (production)
  EOT
  type        = string
  default     = "none"

  validation {
    condition     = contains(["none", "single", "per_az"], var.nat_gateway_mode)
    error_message = "nat_gateway_mode must be one of: none, single, per_az."
  }
}

variable "interface_endpoints" {
  description = <<-EOT
    AWS services to reach privately through interface VPC endpoints (PrivateLink).
    Values are the service suffix after "com.amazonaws.<region>.".
    Defaults cover Bedrock inference, pulling images from ECR, CloudWatch logs/metrics and Secrets Manager.
    Optional extras: "bedrock-agent-runtime" (Agents / Knowledge Bases), "sts", "ssm", "kms".
  EOT
  type        = list(string)
  default = [
    "bedrock-runtime",
    "ecr.api",
    "ecr.dkr",
    "logs",
    "monitoring",
    "secretsmanager",
  ]
}

variable "endpoint_allowed_cidrs" {
  description = "CIDRs allowed to reach interface endpoints on HTTPS. Defaults to the VPC CIDR."
  type        = list(string)
  default     = []
}

variable "endpoint_allowed_security_group_ids" {
  description = "Security groups (e.g. ECS tasks) allowed to reach interface endpoints on HTTPS, in addition to the CIDRs."
  type        = list(string)
  default     = []
}

variable "interface_endpoint_policies" {
  description = "Optional map of endpoint service name => JSON policy document, to restrict what each endpoint can be used for."
  type        = map(string)
  default     = {}
}

variable "s3_endpoint_policy" {
  description = "Optional JSON policy for the S3 gateway endpoint (e.g. limit to ECR layer buckets and your own buckets)."
  type        = string
  default     = null
}

variable "enable_flow_logs" {
  description = "Send VPC flow logs to CloudWatch Logs (recommended for audit and troubleshooting)."
  type        = bool
  default     = true
}

variable "flow_logs_retention_days" {
  description = "Retention for the VPC flow log group."
  type        = number
  default     = 30
}

variable "flow_logs_kms_key_arn" {
  description = "Optional KMS key ARN to encrypt the flow log group."
  type        = string
  default     = null
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}
