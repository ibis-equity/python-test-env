# Separate service roles keep ingestion, orchestration, Redshift COPY, and loading
# permissions scoped to the actions and data paths each component needs.
data "aws_iam_policy_document" "lambda_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "state_machine_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:states:${var.aws_region}:${data.aws_caller_identity.current.account_id}:stateMachine:${local.name}-sales-load"]
    }
  }
}

resource "aws_iam_role" "dispatcher" {
  name               = "${local.name}-dispatcher"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
  tags               = local.common_tags
}

resource "aws_iam_role" "worker" {
  name               = "${local.name}-worker"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
  tags               = local.common_tags
}

resource "aws_iam_role" "state_machine" {
  name               = "${local.name}-state-machine"
  assume_role_policy = data.aws_iam_policy_document.state_machine_assume_role.json
  tags               = local.common_tags
}

resource "aws_iam_role" "copy" {
  name               = "${local.name}-redshift-copy"
  assume_role_policy = data.aws_iam_policy_document.redshift_assume_role.json
  tags               = local.common_tags
}

data "aws_iam_policy_document" "redshift_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["redshift.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy_attachment" "dispatcher_basic" {
  role       = aws_iam_role.dispatcher.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy_attachment" "worker_basic" {
  role       = aws_iam_role.worker.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "dispatcher" {
  name = "${local.name}-dispatcher-access"
  role = aws_iam_role.dispatcher.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["states:StartExecution"]
        Resource = aws_sfn_state_machine.sales_load.arn
      },
      {
        Effect = "Allow"
        Action = [
          "sqs:ReceiveMessage",
          "sqs:DeleteMessage",
          "sqs:ChangeMessageVisibility",
          "sqs:GetQueueAttributes",
        ]
        Resource = aws_sqs_queue.ingest.arn
      },
      {
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterface",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DeleteNetworkInterface",
          "ec2:AssignPrivateIpAddresses",
          "ec2:UnassignPrivateIpAddresses",
        ]
        # Lambda's VPC attachment APIs require wildcard resource scope; the
        # execution role is otherwise limited to its queue and workflow actions.
        Resource = "*"
      },
    ]
  })
}

resource "aws_iam_role_policy" "worker" {
  name = "${local.name}-worker-access"
  role = aws_iam_role.worker.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "DataApi"
        Effect = "Allow"
        # Data API operations are granted separately from the ARN-scoped secret
        # and S3 permissions below.
        Action = [
          "redshift-data:ExecuteStatement",
          "redshift-data:BatchExecuteStatement",
          "redshift-data:DescribeStatement",
        ]
        Resource = "*"
      },
      {
        Sid      = "ReadManagedClusterSecret"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_redshift_cluster.warehouse.master_password_secret_arn
      },
      {
        Sid      = "ReadVersionedIncomingObjects"
        Effect   = "Allow"
        Action   = ["s3:GetObjectVersion"]
        Resource = "${aws_s3_bucket.data.arn}/incoming/sales/*"
      },
      {
        Sid    = "WriteSnapshotsAndManifests"
        Effect = "Allow"
        Action = ["s3:PutObject"]
        Resource = [
          "${aws_s3_bucket.data.arn}/snapshots/*",
          "${aws_s3_bucket.data.arn}/manifests/*",
        ]
      },
      {
        Sid    = "UseDataBucketKey"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:Encrypt",
          "kms:GenerateDataKey",
          "kms:DescribeKey",
        ]
        Resource = aws_kms_key.warehouse.arn
        Condition = {
          StringEquals = {
            "kms:ViaService" = "s3.${var.aws_region}.amazonaws.com"
          }
          StringLike = {
            # S3 Bucket Keys can use the bucket ARN as encryption context; object
            # operations without a bucket key use the object ARN.
            "kms:EncryptionContext:aws:s3:arn" = [
              aws_s3_bucket.data.arn,
              "${aws_s3_bucket.data.arn}/*",
            ]
          }
        }
      },
      {
        Sid    = "ManageLambdaNetworkInterfaces"
        Effect = "Allow"
        Action = [
          "ec2:CreateNetworkInterface",
          "ec2:DescribeNetworkInterfaces",
          "ec2:DeleteNetworkInterface",
          "ec2:AssignPrivateIpAddresses",
          "ec2:UnassignPrivateIpAddresses",
        ]
        # Lambda ENI lifecycle actions do not support useful resource scoping.
        Resource = "*"
      },
    ]
  })
}

resource "aws_iam_role_policy" "state_machine" {
  name = "${local.name}-invoke-worker"
  role = aws_iam_role.state_machine.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["lambda:InvokeFunction"]
        Resource = [aws_lambda_function.worker.arn, "${aws_lambda_function.worker.arn}:*"]
      },
      {
        Effect = "Allow"
        Action = [
          "logs:CreateLogDelivery",
          "logs:GetLogDelivery",
          "logs:UpdateLogDelivery",
          "logs:DeleteLogDelivery",
          "logs:ListLogDeliveries",
          "logs:PutResourcePolicy",
          "logs:DescribeResourcePolicies",
          "logs:DescribeLogGroups",
        ]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.state_machine.arn}:*"
      },
    ]
  })
}

resource "aws_iam_role_policy" "copy" {
  name = "${local.name}-copy-snapshots"
  role = aws_iam_role.copy.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListLoadObjects"
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = aws_s3_bucket.data.arn
        Condition = {
          StringLike = {
            "s3:prefix" = ["snapshots/*", "manifests/*"]
          }
        }
      },
      {
        Sid      = "ReadBucketLocation"
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation"]
        Resource = aws_s3_bucket.data.arn
      },
      {
        Sid    = "ReadSnapshotAndManifestObjects"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion",
        ]
        Resource = [
          "${aws_s3_bucket.data.arn}/snapshots/*",
          "${aws_s3_bucket.data.arn}/manifests/*",
        ]
      },
      {
        Sid    = "DecryptLoadObjects"
        Effect = "Allow"
        Action = [
          "kms:Decrypt",
          "kms:DescribeKey",
        ]
        Resource = aws_kms_key.warehouse.arn
        Condition = {
          StringEquals = {
            "kms:ViaService" = "s3.${var.aws_region}.amazonaws.com"
          }
          StringLike = {
            # Match both encryption-context forms used with and without S3 Bucket Keys.
            "kms:EncryptionContext:aws:s3:arn" = [
              aws_s3_bucket.data.arn,
              "${aws_s3_bucket.data.arn}/*",
            ]
          }
        }
      },
    ]
  })
}
