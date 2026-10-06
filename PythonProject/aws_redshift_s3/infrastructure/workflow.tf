# A Standard workflow submits one load, polls its Redshift statement, and ends
# explicitly on success or a terminal Redshift failure.
# Neither the workflow deadline nor a Lambda timeout automatically cancels an
# already-submitted Data API statement; inspect/cancel remote SQL before replay.
resource "aws_cloudwatch_log_group" "state_machine" {
  name              = "/aws/vendedlogs/states/${local.name}-sales-load"
  retention_in_days = var.log_retention_days

  tags = local.common_tags
}

locals {
  # Retry invocation-service faults only. Validation errors and boto3 ClientError
  # exceptions raised inside worker code are not matched by this list.
  lambda_transient_errors = [
    "Lambda.ServiceException",
    "Lambda.AWSLambdaException",
    "Lambda.SdkClientException",
    "Lambda.TooManyRequestsException",
  ]

  state_machine_definition = {
    Comment        = "Snapshot and load one immutable version of a sales object."
    StartAt        = "Submit"
    TimeoutSeconds = 86400

    States = {
      Submit = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.worker.arn
          Payload = {
            action   = "submit"
            "load.$" = "$" # ".$" evaluates a JSONPath; plain keys would send literal strings.
          }
        }
        ResultSelector = {
          # Optimized Lambda integration wraps the function result in Payload.
          # Retain only the statement ID while preserving original load input.
          "statement_id.$" = "$.Payload.statement_id"
        }
        ResultPath = "$.submission"
        Retry = [{
          # Exponential full jitter avoids synchronized retry bursts; submission
          # retries reuse the worker's deterministic Data API client token.
          ErrorEquals     = local.lambda_transient_errors
          IntervalSeconds = 2
          BackoffRate     = 2
          MaxAttempts     = 5
          MaxDelaySeconds = 30
          JitterStrategy  = "FULL"
        }]
        Next = "WaitBeforePolling"
      }
      WaitBeforePolling = {
        # Poll at a bounded cadence instead of continuously invoking the worker.
        # One-minute cadence limits API cost/history growth but delays detection,
        # not commit: data may become visible before the next successful poll.
        Type    = "Wait"
        Seconds = 60
        Next    = "Poll"
      }
      Poll = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.worker.arn
          Payload = {
            action           = "status"
            "statement_id.$" = "$.submission.statement_id"
          }
        }
        ResultPath = "$.poll"
        Retry = [{
          ErrorEquals     = local.lambda_transient_errors
          IntervalSeconds = 2
          BackoffRate     = 2
          MaxAttempts     = 5
          MaxDelaySeconds = 30
          JitterStrategy  = "FULL"
        }]
        Next = "CheckStatus"
      }
      CheckStatus = {
        Type = "Choice"
        Choices = [
          {
            Variable     = "$.poll.Payload.status"
            StringEquals = "FINISHED"
            Next         = "Succeeded"
          },
          {
            Variable     = "$.poll.Payload.status"
            StringEquals = "FAILED"
            Next         = "CaptureFailure"
          },
          {
            Variable     = "$.poll.Payload.status"
            StringEquals = "ABORTED"
            Next         = "CaptureFailure"
          },
        ]
        # Any nonterminal status returns to the wait state; only the explicit
        # success and terminal failure branches end this execution.
        Default = "WaitBeforePolling"
      }
      CaptureFailure = {
        # Replace the wrapper with the error string so Fail.CausePath exposes
        # Redshift's reason instead of claiming a success-shaped default.
        Type = "Pass"
        Parameters = {
          "error.$" = "$.poll.Payload.error"
        }
        ResultPath = "$.poll"
        Next       = "Failed"
      }
      Succeeded = {
        Type = "Succeed"
      }
      Failed = {
        Type      = "Fail"
        Error     = "RedshiftBatchFailed"
        CausePath = "$.poll.error"
      }
    }
  }
}

resource "aws_sfn_state_machine" "sales_load" {
  name       = "${local.name}-sales-load"
  role_arn   = aws_iam_role.state_machine.arn
  type       = "STANDARD"
  definition = jsonencode(local.state_machine_definition)

  logging_configuration {
    # Disable execution payloads to avoid logging source data. Error messages and
    # identifiers still require controlled log access; console history is separate.
    log_destination        = "${aws_cloudwatch_log_group.state_machine.arn}:*"
    include_execution_data = false
    level                  = "ERROR"
  }

  # Ensure the execution role has invoke and log-delivery permissions at creation.
  depends_on = [aws_iam_role_policy.state_machine]

  tags = {
    Name = "${local.name}-sales-load"
  }
}
