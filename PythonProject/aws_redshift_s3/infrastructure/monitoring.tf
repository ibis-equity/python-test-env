# Optional email notifications and operational alarms for workflow, ingestion,
# and warehouse health. Missing datapoints are treated as non-breaching so idle
# services do not alert.
# Non-breaching missing data is not a heartbeat: a broken publisher may be silent.
# Thresholds are starting points; tune to measured freshness, capacity and incident SLAs.
resource "aws_sns_topic" "alarms" {
  count = var.alarm_email == "" ? 0 : 1

  name = "${local.name}-alarms"
  tags = local.common_tags
}

resource "aws_sns_topic_subscription" "alarm_email" {
  # Terraform creates a pending subscription; notifications require the user
  # to follow the SNS confirmation email. Subscription creation is not delivery proof.
  count = var.alarm_email == "" ? 0 : 1

  topic_arn = aws_sns_topic.alarms[0].arn
  protocol  = "email"
  endpoint  = var.alarm_email
}

locals {
  # With no recipient configured, alarms remain visible in CloudWatch without
  # notification actions.
  alarm_actions = var.alarm_email == "" ? [] : [aws_sns_topic.alarms[0].arn]
}

resource "aws_cloudwatch_metric_alarm" "state_machine_failed" {
  # Successful SQS dispatch is only acceptance. This alarm watches downstream
  # execution failure after its notification may already have been acknowledged.
  alarm_name          = "${local.name}-sales-load-failed"
  alarm_description   = "One or more sales-load Standard executions failed."
  namespace           = "AWS/States"
  metric_name         = "ExecutionsFailed"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    StateMachineArn = aws_sfn_state_machine.sales_load.arn
  }
  alarm_actions = local.alarm_actions
  tags          = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "state_machine_timed_out" {
  alarm_name          = "${local.name}-sales-load-timed-out"
  alarm_description   = "One or more sales-load Standard executions timed out."
  namespace           = "AWS/States"
  metric_name         = "ExecutionsTimedOut"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    StateMachineArn = aws_sfn_state_machine.sales_load.arn
  }
  alarm_actions = local.alarm_actions
  tags          = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "dispatcher_errors" {
  # Caught per-message failures returned as batchItemFailures may not increment
  # Lambda Errors. Queue age and DLQ depth are essential complementary signals.
  alarm_name          = "${local.name}-dispatcher-errors"
  alarm_description   = "The SQS sales dispatcher Lambda reported errors."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    FunctionName = aws_lambda_function.dispatcher.function_name
  }
  alarm_actions = local.alarm_actions
  tags          = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "worker_errors" {
  # A SQL failure returned by status can be logged without throwing a Lambda
  # error. The state-machine failure alarm covers that terminal SQL outcome.
  alarm_name          = "${local.name}-worker-errors"
  alarm_description   = "The Redshift load worker Lambda reported errors."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    FunctionName = aws_lambda_function.worker.function_name
  }
  alarm_actions = local.alarm_actions
  tags          = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "dead_letter_messages" {
  alarm_name          = "${local.name}-ingest-dlq-messages"
  alarm_description   = "Messages are accumulating in the sales-ingestion dead-letter queue."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    QueueName = aws_sqs_queue.dead_letter.name
  }
  alarm_actions = local.alarm_actions
  tags          = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "ingest_age" {
  # Seconds waiting in intake, not end-to-end warehouse freshness; active
  # workflows and queued Redshift transactions need separate investigation.
  alarm_name          = "${local.name}-ingest-backlog-age"
  alarm_description   = "An ingestion notification has waited at least five minutes."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 300
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    QueueName = aws_sqs_queue.ingest.name
  }
  alarm_actions = local.alarm_actions
  tags          = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "redshift_cpu" {
  # Three consecutive five-minute averages emphasize sustained CPU pressure.
  # Correlate queue wait, spill and query plans before resizing compute.
  alarm_name          = "${local.name}-redshift-high-cpu"
  alarm_description   = "Redshift CPU utilization has been high for 15 minutes."
  namespace           = "AWS/Redshift"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    ClusterIdentifier = aws_redshift_cluster.warehouse.cluster_identifier
  }
  alarm_actions = local.alarm_actions
  tags          = local.common_tags
}

resource "aws_cloudwatch_metric_alarm" "redshift_storage" {
  # Disk utilization is an operational signal, not a forecast of all RA3 managed
  # storage costs. Check table growth, maintenance headroom and snapshots too.
  alarm_name          = "${local.name}-redshift-high-storage"
  alarm_description   = "Redshift disk utilization is approaching cluster capacity."
  namespace           = "AWS/Redshift"
  metric_name         = "PercentageDiskSpaceUsed"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  dimensions = {
    ClusterIdentifier = aws_redshift_cluster.warehouse.cluster_identifier
  }
  alarm_actions = local.alarm_actions
  tags          = local.common_tags
}
