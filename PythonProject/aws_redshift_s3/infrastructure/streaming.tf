# Optional Kinesis and/or existing MSK landing paths write versioned input batches
# for the same downstream sales-load workflow as queued file ingestion.
# This is S3 micro-batching, not native Redshift streaming materialized views.
# With both inputs disabled all counted resources below are omitted.
variable "enable_kinesis" {
  description = "Provision an on-demand Kinesis sales stream and its landing consumer."
  type        = bool
  default     = false
}

variable "msk_cluster_arn" {
  # An existing same-account/region provisioned cluster/topic is required.
  # This stack does not create brokers, configure their security groups, or
  # grant topic ACLs; those prerequisites belong to the cluster's owner.
  description = "Optional existing provisioned Amazon MSK cluster ARN; broker network access must be configured."
  type        = string
  default     = ""
  validation {
    condition     = var.msk_cluster_arn == "" || can(regex("^arn:aws:kafka:[a-z0-9-]+:[0-9]{12}:cluster/[^/]+/[^/]+$", var.msk_cluster_arn))
    error_message = "msk_cluster_arn must be empty or a provisioned MSK cluster ARN in the AWS commercial partition."
  }
}

variable "msk_topic" {
  # Topic names are also interpolated into IAM resource ARNs. Rejecting wildcard
  # characters prevents a topic setting from widening broker authorization.
  description = "Existing MSK topic containing sales JSON snapshot values."
  type        = string
  default     = "sales"
  validation {
    condition     = can(regex("^[a-zA-Z0-9._-]{1,249}$", var.msk_topic)) && !contains([".", ".."], var.msk_topic)
    error_message = "msk_topic must be a valid nonempty Kafka topic name, not an IAM wildcard."
  }
}

variable "msk_scram_secret_arn" {
  # Empty selects IAM auth. SCRAM requires an associated AmazonMSK_ secret and
  # broker ACLs, with permission on its customer-managed encryption key.
  description = "Optional Secrets Manager SCRAM credential for the existing MSK cluster; otherwise IAM auth is used."
  type        = string
  default     = ""
}

locals {
  enable_streaming = var.enable_kinesis || var.msk_cluster_arn != ""
}

resource "aws_kinesis_stream" "sales" {
  # Seven-day retention is the recovery window for discarded record metadata.
  # On-demand scales service capacity, not the downstream serialized warehouse writer.
  count = var.enable_kinesis ? 1 : 0

  name             = "${local.name}-sales"
  retention_period = 168
  # AWS-managed Kinesis encryption avoids adding a separate customer-key policy.
  encryption_type = "KMS"
  kms_key_id      = "alias/aws/kinesis"
  stream_mode_details {
    stream_mode = "ON_DEMAND"
  }
  tags = local.common_tags
}

data "aws_kms_key" "kinesis" {
  # Resolve after stream creation so a first-use AWS-managed key exists before
  # building the consumer's decrypt permission.
  count      = var.enable_kinesis ? 1 : 0
  key_id     = "alias/aws/kinesis"
  depends_on = [aws_kinesis_stream.sales]
}

data "aws_secretsmanager_secret" "msk_scram" {
  # Read secret metadata, not username/password into state. The execution role
  # retrieves credentials at runtime; the secret must already be configured for MSK.
  count = var.msk_cluster_arn != "" && var.msk_scram_secret_arn != "" ? 1 : 0
  arn   = var.msk_scram_secret_arn
}

data "aws_kms_key" "msk_scram" {
  count  = var.msk_cluster_arn != "" && var.msk_scram_secret_arn != "" ? 1 : 0
  key_id = data.aws_secretsmanager_secret.msk_scram[0].kms_key_id
}

resource "aws_sqs_queue" "stream_failures" {
  # Kinesis discard destination contains failure/sequence metadata, not original
  # sales bytes. Fourteen-day queue retention does not extend seven-day stream
  # retention: operators must recover source records before they expire.
  count = var.enable_kinesis ? 1 : 0

  name                      = "${local.name}-kinesis-failures"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
  tags                      = local.common_tags
}

resource "aws_iam_role" "stream_ingest" {
  count = local.enable_streaming ? 1 : 0

  name               = "${local.name}-stream-ingest"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
  tags               = local.common_tags
}

resource "aws_iam_role_policy_attachment" "stream_logs" {
  count = local.enable_streaming ? 1 : 0

  role       = aws_iam_role.stream_ingest[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "stream_ingest" {
  # One shared landing role is created for either input. Common permissions
  # allow both stream landing prefixes; concat adds only enabled-source actions.
  # No Data API/admin-secret permission is granted; optional SCRAM adds access
  # only to its selected broker-authentication secret.
  count = local.enable_streaming ? 1 : 0

  name = "${local.name}-stream-access"
  role = aws_iam_role.stream_ingest[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Effect = "Allow"
        Action = ["s3:PutObject", "s3:GetObject"]
        # PutObject uses IfNoneMatch to preserve retry identity; GetObject allows
        # HEAD verification of existing hash metadata. Neither grants deletion.
        Resource = ["${aws_s3_bucket.data.arn}/incoming/sales/kinesis/*", "${aws_s3_bucket.data.arn}/incoming/sales/kafka/*"]
      },
      {
        Effect = "Allow"
        Action = ["kms:GenerateDataKey", "kms:Decrypt"]
        # Unlike worker/COPY policies, this constrains service/key but not the
        # S3 encryption-context prefix. The S3 IAM statement limits object paths.
        Resource = aws_kms_key.warehouse.arn
        Condition = {
          StringEquals = { "kms:ViaService" = "s3.${var.aws_region}.amazonaws.com" }
        }
      }
      ], var.enable_kinesis ? [
      {
        Effect   = "Allow"
        Action   = ["kinesis:DescribeStream", "kinesis:DescribeStreamSummary", "kinesis:GetRecords", "kinesis:GetShardIterator", "kinesis:ListShards", "kinesis:SubscribeToShard"]
        Resource = aws_kinesis_stream.sales[0].arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = data.aws_kms_key.kinesis[0].arn
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.stream_failures[0].arn
      }
      ] : [], var.msk_cluster_arn != "" ? [
      {
        Effect   = "Allow"
        Action   = ["kafka:DescribeCluster", "kafka:DescribeClusterV2", "kafka:GetBootstrapBrokers", "kafka:ListScramSecrets"]
        Resource = var.msk_cluster_arn
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:CreateNetworkInterface", "ec2:DescribeNetworkInterfaces", "ec2:DeleteNetworkInterface", "ec2:DescribeVpcs", "ec2:DescribeSubnets", "ec2:DescribeSecurityGroups"]
        Resource = "*"
      }
      ] : [], var.msk_cluster_arn != "" && var.msk_scram_secret_arn == "" ? [
      {
        Effect   = "Allow"
        Action   = ["kafka-cluster:Connect", "kafka-cluster:DescribeCluster"]
        Resource = var.msk_cluster_arn
      },
      {
        Effect = "Allow"
        Action = ["kafka-cluster:DescribeTopic", "kafka-cluster:ReadData"]
        # MSK topic/group ARN forms retain the cluster name and UUID, then append
        # the topic/group. Cluster control APIs and broker data-plane APIs differ.
        Resource = "${replace(var.msk_cluster_arn, ":cluster/", ":topic/")}/${var.msk_topic}"
      },
      {
        Effect   = "Allow"
        Action   = ["kafka-cluster:DescribeGroup", "kafka-cluster:AlterGroup"]
        Resource = "${replace(var.msk_cluster_arn, ":cluster/", ":group/")}/${local.name}-sales"
      }
      ] : [], var.msk_cluster_arn != "" && var.msk_scram_secret_arn != "" ? [
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
        Resource = var.msk_scram_secret_arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = data.aws_kms_key.msk_scram[0].arn
      }
    ] : [])
  })
}

resource "aws_cloudwatch_log_group" "stream_ingest" {
  count = local.enable_streaming ? 1 : 0

  name              = "/aws/lambda/${local.name}-stream-ingest"
  retention_in_days = var.log_retention_days
  tags              = local.common_tags
}

resource "aws_lambda_function" "stream_ingest" {
  # Reuse the handler archive but select stream_ingest.handler. No vpc_config:
  # the function writes S3 through Lambda-managed networking; the MSK poller
  # separately creates interfaces in the existing broker VPC.
  count = local.enable_streaming ? 1 : 0

  function_name    = "${local.name}-stream-ingest"
  role             = aws_iam_role.stream_ingest[0].arn
  runtime          = "python3.12"
  handler          = "stream_ingest.handler"
  filename         = data.archive_file.worker.output_path
  source_code_hash = data.archive_file.worker.output_base64sha256
  timeout          = 60
  memory_size      = 512
  environment {
    variables = { DATA_BUCKET = aws_s3_bucket.data.bucket }
  }
  depends_on = [
    # Land only after versioning/encryption and notifications are ready, so a
    # successful object write can enter the downstream pipeline with a VersionId.
    aws_iam_role_policy.stream_ingest,
    aws_iam_role_policy_attachment.stream_logs,
    aws_cloudwatch_log_group.stream_ingest,
    aws_s3_bucket_versioning.data,
    aws_s3_bucket_server_side_encryption_configuration.data,
    aws_s3_bucket_notification.incoming_sales,
  ]
  tags = local.common_tags
}

resource "aws_lambda_event_source_mapping" "kinesis_sales" {
  count = var.enable_kinesis ? 1 : 0

  # Event-source retries are at-least-once and may redeliver records; the landing
  # handler and consumers must tolerate duplicates.
  event_source_arn  = aws_kinesis_stream.sales[0].arn
  function_name     = aws_lambda_function.stream_ingest[0].arn
  starting_position = "TRIM_HORIZON"
  # Up to 500 records/30s are buffered, subject to Lambda payload limits.
  # Whole-batch validation precedes any S3 write; bisection isolates poison rows
  # but changes batch boundaries, so downstream duplicates remain possible.
  batch_size                         = 500
  maximum_batching_window_in_seconds = 30
  maximum_retry_attempts             = 10
  maximum_record_age_in_seconds      = 86400
  bisect_batch_on_function_error     = true
  destination_config {
    # Retry exhaustion or record-age expiration discards records to this metadata
    # destination; watch DestinationDeliveryFailures as well as its queue depth.
    on_failure {
      destination_arn = aws_sqs_queue.stream_failures[0].arn
    }
  }
}

resource "aws_lambda_event_source_mapping" "msk_sales" {
  count = var.msk_cluster_arn != "" ? 1 : 0

  # Kafka offset retries may also redeliver records, so processing should be
  # idempotent even though this mapping has no Kinesis-style failure destination.
  event_source_arn                   = var.msk_cluster_arn
  function_name                      = aws_lambda_function.stream_ingest[0].arn
  topics                             = [var.msk_topic]
  starting_position                  = "TRIM_HORIZON"
  batch_size                         = 500
  maximum_batching_window_in_seconds = 30
  amazon_managed_kafka_event_source_config {
    # A reused group resumes committed offsets; TRIM_HORIZON applies only when
    # the group has no committed position. Changing group identity can replay data.
    consumer_group_id = "${local.name}-sales"
  }
  dynamic "source_access_configuration" {
    # Emit no SCRAM block for IAM auth. This mapping configures no poison-record
    # cutoff or failure destination; persistent failures can stall partitions.
    for_each = var.msk_scram_secret_arn == "" ? [] : [var.msk_scram_secret_arn]
    content {
      type = "SASL_SCRAM_512_AUTH"
      uri  = source_access_configuration.value
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "stream_errors" {
  count = local.enable_streaming ? 1 : 0

  alarm_name          = "${local.name}-stream-ingest-errors"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  # Treat missing data as idle; silence alone cannot prove the consumer is healthy.
  treat_missing_data = "notBreaching"
  dimensions         = { FunctionName = aws_lambda_function.stream_ingest[0].function_name }
  alarm_actions      = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "kinesis_age" {
  # IteratorAge is milliseconds: 300000 means five minutes behind source records.
  # It measures landing-consumer lag, not when Redshift commits the resulting file.
  count = var.enable_kinesis ? 1 : 0

  alarm_name          = "${local.name}-kinesis-iterator-age"
  namespace           = "AWS/Lambda"
  metric_name         = "IteratorAge"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 300000
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions          = { FunctionName = aws_lambda_function.stream_ingest[0].function_name }
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "stream_failure_messages" {
  count = var.enable_kinesis ? 1 : 0

  alarm_name          = "${local.name}-kinesis-failed-batches"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  dimensions          = { QueueName = aws_sqs_queue.stream_failures[0].name }
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "stream_destination_errors" {
  count = var.enable_kinesis ? 1 : 0

  alarm_name          = "${local.name}-stream-destination-delivery-errors"
  namespace           = "AWS/Lambda"
  metric_name         = "DestinationDeliveryFailures"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions          = { FunctionName = aws_lambda_function.stream_ingest[0].function_name }
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "kafka_lag" {
  # OffsetLag is a record-offset distance, not elapsed milliseconds. 10000 over
  # two periods needs tuning for traffic rate and cannot stand in for a time SLA.
  count = var.msk_cluster_arn != "" ? 1 : 0

  alarm_name          = "${local.name}-kafka-offset-lag"
  namespace           = "AWS/Lambda"
  metric_name         = "OffsetLag"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 2
  threshold           = 10000
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions          = { FunctionName = aws_lambda_function.stream_ingest[0].function_name }
  alarm_actions       = local.alarm_actions
}

output "kinesis_stream_name" {
  # Null outputs are absent from ordinary terraform output when the path is disabled.
  value = var.enable_kinesis ? aws_kinesis_stream.sales[0].name : null
}

output "stream_ingest_function" {
  value = local.enable_streaming ? aws_lambda_function.stream_ingest[0].function_name : null
}

output "kinesis_failure_queue_url" {
  value = var.enable_kinesis ? aws_sqs_queue.stream_failures[0].url : null
}
