# Deployment inputs and guardrails for the private production-baseline warehouse.
# Use ignored terraform.tfvars for real values. Validation catches naming/shape
# mistakes, not account permissions, service availability, or capacity suitability.
variable "aws_region" {
  description = "AWS region for the private warehouse and its service endpoints."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  # Together with environment this names IAM roles, cluster, functions and queues.
  # Renaming a deployed environment can require replacements; always inspect the plan.
  description = "Short lowercase prefix used in resource names."
  type        = string
  default     = "retail-warehouse"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,19}$", var.project))
    error_message = "project must be 2-20 lowercase letters, numbers, or hyphens and start with a letter."
  }
}

variable "environment" {
  # A label does not isolate state/accounts. Maintain separate backends and
  # preferably accounts for dev/prod instead of changing labels in shared state.
  description = "Deployment environment; the default is a production baseline."
  type        = string
  default     = "prod"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,11}$", var.environment))
    error_message = "environment must be 2-12 lowercase letters, numbers, or hyphens and start with a letter."
  }
}

variable "vpc_cidr" {
  # Eight extra subnet bits in network.tf produce /24-/26 subnets. Account for
  # endpoint/Lambda ENIs and future peering before selecting nonoverlapping space.
  description = "Private VPC address space. Two /24 to /26 private subnets are derived from it."
  type        = string
  default     = "10.40.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0)) && can(regex("/1[6-8]$", var.vpc_cidr))
    error_message = "vpc_cidr must be a valid IPv4 CIDR with a prefix between /16 and /18."
  }
}

variable "redshift_node_type" {
  # RA3 allows managed storage to grow separately from compute; the default
  # node type is a starting point, not a measured throughput recommendation.
  description = "RA3 node type for the provisioned Redshift cluster."
  type        = string
  default     = "ra3.xlplus"

  validation {
    condition     = contains(["ra3.xlplus", "ra3.4xlarge", "ra3.16xlarge"], var.redshift_node_type)
    error_message = "redshift_node_type must be an RA3 node type."
  }
}

variable "redshift_node_count" {
  description = "Number of RA3 nodes; production baseline requires at least two."
  type        = number
  default     = 2

  validation {
    condition     = var.redshift_node_count >= 2 && var.redshift_node_count == floor(var.redshift_node_count)
    error_message = "redshift_node_count must be an integer of at least 2."
  }
}

variable "redshift_database" {
  description = "Initial Redshift database name."
  type        = string
  default     = "retail"

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,62}$", var.redshift_database))
    error_message = "redshift_database must be a lowercase SQL identifier of at most 63 characters."
  }
}

variable "redshift_master_username" {
  description = "Initial Redshift administrator username; the password is managed by Redshift."
  type        = string
  default     = "retail_admin"

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,127}$", var.redshift_master_username))
    error_message = "redshift_master_username must be a lowercase identifier beginning with a letter."
  }
}

variable "enable_object_lock" {
  # False avoids irreversible compliance commitments in development. Enabling
  # retention protects versions bucket-wide and can prevent timely decommission.
  description = "Opt in to irreversible S3 Object Lock and bucket-wide compliance retention."
  type        = bool
  default     = false
}

variable "object_lock_retention_days" {
  description = "S3 Object Lock compliance retention applied to every data-bucket object."
  type        = number
  default     = 365

  validation {
    condition     = var.object_lock_retention_days >= 1 && var.object_lock_retention_days == floor(var.object_lock_retention_days)
    error_message = "object_lock_retention_days must be a positive integer."
  }
}

variable "snapshot_retention_days" {
  # This governs automated cluster snapshots, not S3 input or final-snapshot
  # retention. RPO/RTO require restore exercises and business-specific settings.
  description = "Automated Redshift snapshot retention in days."
  type        = number
  default     = 7

  validation {
    condition     = var.snapshot_retention_days >= 1 && var.snapshot_retention_days <= 35
    error_message = "snapshot_retention_days must be between 1 and 35."
  }
}

variable "log_retention_days" {
  # Applied to explicitly managed Lambda, workflow and Redshift log groups.
  # Supported day values are CloudWatch's discrete options, not arbitrary integers.
  description = "Retention for Redshift and Step Functions CloudWatch logs."
  type        = number
  default     = 90

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a supported CloudWatch Logs retention period."
  }
}

variable "alarm_email" {
  # Empty means alarms exist with no notification actions; an email subscription
  # additionally requires the recipient's confirmation outside Terraform.
  description = "Optional email subscription for operational alarms; the recipient must confirm it."
  type        = string
  default     = ""
}

variable "tags" {
  description = "Additional tags applied to supported resources."
  type        = map(string)
  default     = {}
}
