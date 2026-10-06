# S3 object-created events enter a retryable queue; exhausted deliveries are
# retained separately for investigation and replay.
# A standard queue and S3 notifications are at-least-once and can reorder events.
# Source-version identities and warehouse timestamp rules handle those semantics.
resource "aws_sqs_queue" "dead_letter" {
  # Fourteen-day retention gives operators time to inspect poison notifications;
  # it is not the original sales payload and does not restart failed workflows.
  name                      = "${local.name}-ingest-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true

  tags = {
    Name = "${local.name}-ingest-dlq"
  }
}

resource "aws_sqs_queue" "ingest" {
  # 360s visibility exceeds six times the dispatcher's 30s timeout plus its 5s
  # batch window. Reevaluate this together with any Lambda timeout changes.
  name                       = "${local.name}-ingest"
  visibility_timeout_seconds = 360
  message_retention_seconds  = 345600
  receive_wait_time_seconds  = 20
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    # Exhausted notification delivery goes to the DLQ after five receives.
    # Warehouse failures after a successful workflow start are monitored separately.
    deadLetterTargetArn = aws_sqs_queue.dead_letter.arn
    maxReceiveCount     = 5
  })

  tags = {
    Name = "${local.name}-ingest"
  }
}

data "aws_iam_policy_document" "ingest_queue" {
  # Allow notifications only from this bucket/account, not arbitrary S3 buckets.
  # Queue encryption uses SQS-managed SSE, so no S3-to-SQS customer KMS grant is needed.
  statement {
    sid    = "AllowS3NotificationsFromDataBucket"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["s3.amazonaws.com"]
    }

    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.ingest.arn]

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.data.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sqs_queue_policy" "ingest" {
  queue_url = aws_sqs_queue.ingest.id
  policy    = data.aws_iam_policy_document.ingest_queue.json
}

resource "aws_s3_bucket_notification" "incoming_sales" {
  bucket = aws_s3_bucket.data.id

  queue {
    # Prefix-only filtering accepts .json/.jsonl and gzip variants. Dispatcher
    # validates extensions; snapshot/manifest writes do not recursively trigger loads.
    queue_arn     = aws_sqs_queue.ingest.arn
    events        = ["s3:ObjectCreated:*"]
    filter_prefix = "incoming/sales/"
  }

  # Create the destination policy and bucket protections before S3 validates and
  # activates its notification destination.
  depends_on = [
    aws_sqs_queue_policy.ingest,
    aws_s3_bucket_versioning.data,
    aws_s3_bucket_server_side_encryption_configuration.data,
    aws_s3_bucket_object_lock_configuration.data,
  ]
}
