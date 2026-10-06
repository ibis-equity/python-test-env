# Shared provider setup, naming/tags, and Redshift workload-management configuration.
# All .tf files in this directory share this provider and state. No remote backend
# is configured here; production needs encrypted, locked state per environment.
terraform {
  required_version = ">= 1.5.0"

  required_providers {
    # Constraints permit compatible updates; .terraform.lock.hcl records the
    # selected versions/checksums. Commit the lock, not downloaded provider binaries.
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = local.common_tags
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

locals {
  name = "${var.project}-${var.environment}"

  common_tags = merge(var.tags, {
    # Later arguments win, so callers cannot override these ownership tags.
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "Terraform"
  })

  log_exports = toset(["connectionlog", "userlog", "useractivitylog"])

  # Keep workload-specific queues ahead of the ungrouped catch-all; the short-query
  # queue is a separate final entry so it can serve eligible short-running queries.
  wlm_json_configuration = jsonencode([
    # Worker submit sets query_group='etl' inside its shared batch session.
    # Auto WLM chooses concurrency/memory; do not add manual memory percentages.
    {
      auto_wlm            = true
      query_group         = ["etl"]
      priority            = "normal"
      concurrency_scaling = "off"
      rules = [{
        # QMR measures execution, not queue time. Abort does not stop COPY or
        # maintenance statements; it is not a universal one-hour SQL deadline.
        rule_name = "abort_long_etl"
        predicate = [{
          metric_name = "query_execution_time"
          operator    = ">"
          value       = 3600
        }]
        action = "abort"
      }]
    },
    {
      auto_wlm    = true
      query_group = ["reporting"]
      # BI clients must set this group in the same session as their query.
      # Labels are not authorization controls; database grants remain separate.
      priority            = "high"
      concurrency_scaling = "off"
      rules = [{
        rule_name = "abort_long_report"
        predicate = [{
          metric_name = "query_execution_time"
          operator    = ">"
          value       = 3600
        }]
        action = "abort"
      }]
    },
    {
      auto_wlm = true
      # Ungrouped workloads land here after the specific queues. Scaling stays
      # off in all queues to avoid unreviewed extra capacity charges.
      priority            = "normal"
      concurrency_scaling = "off"
    },
    {
      short_query_queue = true
    }
  ])
}
