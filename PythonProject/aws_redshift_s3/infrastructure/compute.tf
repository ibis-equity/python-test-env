# Package and run the SQS dispatcher and Redshift Data API worker in private
# subnets; both depend on the endpoints defined in network.tf.
# Both ZIPs contain the same handler directory; handler selects the entry point.
# boto3 comes from the Lambda runtime, not from the local .venv or requirements.
data "archive_file" "dispatcher" {
  type        = "zip"
  source_dir  = "${path.module}/../lambda"
  output_path = "${path.module}/${local.name}-dispatcher.zip"
  excludes    = ["**/__pycache__/**", "**/*.pyc"]
}

data "archive_file" "worker" {
  type        = "zip"
  source_dir  = "${path.module}/../lambda"
  output_path = "${path.module}/${local.name}-worker.zip"
  excludes    = ["**/__pycache__/**", "**/*.pyc"]
}

resource "aws_cloudwatch_log_group" "lambda" {
  for_each = toset(["dispatcher", "worker"])

  name              = "/aws/lambda/${local.name}-${each.key}"
  retention_in_days = var.log_retention_days
  tags              = local.common_tags
}

resource "aws_lambda_function" "dispatcher" {
  function_name    = "${local.name}-dispatcher"
  description      = "Starts one Standard Step Functions execution per versioned incoming sales object."
  role             = aws_iam_role.dispatcher.arn
  runtime          = "python3.12"
  handler          = "dispatcher.handler"
  filename         = data.archive_file.dispatcher.output_path
  source_code_hash = data.archive_file.dispatcher.output_base64sha256 # Redeploy when packaged bytes change.
  timeout          = 30
  memory_size      = 256

  environment {
    # These are resource locators, not credentials. The execution role authorizes API use.
    variables = {
      STATE_MACHINE_ARN = aws_sfn_state_machine.sales_load.arn
      DATA_BUCKET       = aws_s3_bucket.data.bucket
    }
  }

  vpc_config {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  # Provision permissions, logging, and private service paths before deployment.
  depends_on = [
    aws_iam_role_policy.dispatcher,
    aws_iam_role_policy_attachment.dispatcher_basic,
    aws_vpc_endpoint.states,
    aws_vpc_endpoint.logs,
    aws_vpc_endpoint.s3,
    aws_cloudwatch_log_group.lambda,
  ]

  tags = {
    Name = "${local.name}-dispatcher"
  }
}

resource "aws_lambda_function" "worker" {
  # The 15-minute budget accommodates an S3 snapshot copy, not a synchronous SQL wait.
  # submit returns a statement ID; Step Functions calls status in later invocations.
  function_name    = "${local.name}-worker"
  description      = "Snapshots versioned sales inputs and submits/polls Redshift Data API batches."
  role             = aws_iam_role.worker.arn
  runtime          = "python3.12"
  handler          = "worker.handler"
  filename         = data.archive_file.worker.output_path
  source_code_hash = data.archive_file.worker.output_base64sha256
  timeout          = 900
  memory_size      = 512

  environment {
    variables = {
      REDSHIFT_CLUSTER_ID = aws_redshift_cluster.warehouse.cluster_identifier
      REDSHIFT_DATABASE   = var.redshift_database
      # Initial admin identity enables bootstrap. Production must change both this
      # locator and iam.tf to a dedicated loader secret with reviewed database grants.
      REDSHIFT_SECRET_ARN = aws_redshift_cluster.warehouse.master_password_secret_arn
      COPY_ROLE_ARN       = aws_iam_role.copy.arn
      DATA_BUCKET         = aws_s3_bucket.data.bucket
    }
  }

  vpc_config {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  # Ensure the worker can reach its Data API, secret, logs, and S3 dependencies.
  depends_on = [
    aws_iam_role_policy.worker,
    aws_iam_role_policy_attachment.worker_basic,
    aws_vpc_endpoint.redshift_data,
    aws_vpc_endpoint.secrets_manager,
    aws_vpc_endpoint.logs,
    aws_vpc_endpoint.s3,
    aws_cloudwatch_log_group.lambda,
  ]

  tags = {
    Name = "${local.name}-worker"
  }
}

resource "aws_lambda_event_source_mapping" "ingest" {
  # Lambda polls SQS using dispatcher role permissions; no S3->Lambda invoke
  # permission is needed. Acknowledged messages mean workflow acceptance, not SQL commit.
  # This mapping does not cap downstream active workflow or Redshift statement counts.
  event_source_arn                   = aws_sqs_queue.ingest.arn
  function_name                      = aws_lambda_function.dispatcher.arn
  batch_size                         = 10
  maximum_batching_window_in_seconds = 5 # Coalesce notifications without lengthy intake delay.
  function_response_types            = ["ReportBatchItemFailures"]
  enabled                            = true

  # Report per-message failures so successful SQS items need not be retried.
  depends_on = [aws_iam_role_policy.dispatcher]
}
