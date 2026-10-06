# Shared provider setup, naming/tags, and Redshift workload-management configuration.
terraform {
  required_version = ">= 1.5.0"

  required_providers {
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
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "Terraform"
  })

  log_exports = toset(["connectionlog", "userlog", "useractivitylog"])

  # Keep workload-specific queues ahead of the ungrouped catch-all; the short-query
  # queue is a separate final entry so it can serve eligible short-running queries.
  wlm_json_configuration = jsonencode([
    {
      auto_wlm            = true
      query_group         = ["etl"]
      priority            = "normal"
      concurrency_scaling = "off"
      rules = [{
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
      auto_wlm            = true
      query_group         = ["reporting"]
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
      auto_wlm            = true
      priority            = "normal"
      concurrency_scaling = "off"
    },
    {
      short_query_queue = true
    }
  ])
}
