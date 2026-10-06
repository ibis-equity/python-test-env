# Private multi-node RA3 warehouse, encrypted at rest and configured for Auto WLM.
# A subnet group spanning two AZs does not configure Redshift Multi-AZ: this
# cluster has no multi_az setting. Do not infer HA/RTO guarantees from placement.
resource "aws_redshift_subnet_group" "warehouse" {
  name        = "${local.name}-private"
  description = "Private subnets in two Availability Zones for the retail warehouse."
  subnet_ids  = aws_subnet.private[*].id

  tags = {
    Name = "${local.name}-private"
  }
}

resource "aws_redshift_parameter_group" "warehouse" {
  # Cluster-wide parameters affect every database. Changes may require a reboot
  # or new sessions; inspect AWS pending-apply status during planned maintenance.
  # Auto WLM lives inside wlm_json_configuration, not a separate auto_wlm parameter.
  name        = "${local.name}-parameters"
  description = "SSL-only retail warehouse with Auto WLM and ETL/reporting priorities."
  family      = "redshift-1.0"

  parameter {
    name  = "require_ssl"
    value = "true"
  }

  parameter {
    name  = "enable_user_activity_logging"
    value = "true"
  }

  parameter {
    name  = "wlm_json_configuration"
    value = local.wlm_json_configuration
  }

  tags = {
    Name = "${local.name}-parameters"
  }
}

resource "aws_redshift_cluster" "warehouse" {
  # Terraform provisions infrastructure only; main.py bootstrap installs SQL.
  # RA3 nodes incur cost while idle. Node-count validation is only a baseline,
  # not validation of every AWS regional quota or node-type capacity limit.
  cluster_identifier                  = local.name
  cluster_type                        = "multi-node"
  node_type                           = var.redshift_node_type
  number_of_nodes                     = var.redshift_node_count
  database_name                       = var.redshift_database
  master_username                     = var.redshift_master_username
  manage_master_password              = true # Redshift stores/rotates the password in Secrets Manager.
  cluster_subnet_group_name           = aws_redshift_subnet_group.warehouse.name
  cluster_parameter_group_name        = aws_redshift_parameter_group.warehouse.name
  vpc_security_group_ids              = [aws_security_group.redshift.id]
  iam_roles                           = [aws_iam_role.copy.arn]
  publicly_accessible                 = false
  encrypted                           = true
  kms_key_id                          = aws_kms_key.warehouse.arn
  enhanced_vpc_routing                = true # COPY traffic follows the private S3 gateway route.
  automated_snapshot_retention_period = var.snapshot_retention_days
  final_snapshot_identifier           = "${local.name}-final" # Check name collisions before intentional teardown.
  allow_version_upgrade               = true

  lifecycle {
    # Terraform must not destroy the warehouse implicitly; intentional removal
    # requires changing this guard and handling the final snapshot deliberately.
    prevent_destroy = true
  }

  # Ensure COPY permissions and private S3 routing are ready before cluster creation.
  depends_on = [
    aws_iam_role_policy.copy,
    aws_vpc_endpoint.s3,
  ]

  tags = {
    Name = "${local.name}-cluster"
  }
}

resource "aws_redshift_logging" "warehouse" {
  # useractivitylog also requires enable_user_activity_logging above. Audit logs
  # can contain SQL text: retention and access controls must reflect data sensitivity.
  cluster_identifier   = aws_redshift_cluster.warehouse.cluster_identifier
  log_destination_type = "cloudwatch"
  log_exports          = sort(tolist(local.log_exports))

  depends_on = [aws_cloudwatch_log_group.redshift]
}

resource "aws_cloudwatch_log_group" "redshift" {
  for_each = local.log_exports

  name              = "/aws/redshift/cluster/${local.name}/${each.key}"
  retention_in_days = var.log_retention_days

  tags = local.common_tags
}
