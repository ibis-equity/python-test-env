# Shared KMS key and versioned, private S3 data lake used by ingestion and COPY.
resource "random_id" "bucket_suffix" {
  byte_length = 4
}

resource "aws_kms_key" "warehouse" {
  description             = "Encryption key for ${local.name} Redshift storage and S3 data."
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.kms_key.json

  tags = {
    Name = "${local.name}-data"
  }
}

resource "aws_kms_alias" "warehouse" {
  name          = "alias/${local.name}-data"
  target_key_id = aws_kms_key.warehouse.key_id
}

data "aws_iam_policy_document" "kms_key" {
  # Account-root delegation lets account IAM policies grant key use while service
  # statements below constrain direct Redshift use to this region's service path.
  statement {
    sid    = "EnableAccountIAMPolicies"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions   = ["kms:*"]
    resources = ["*"]
  }

  statement {
    sid    = "AllowRedshiftServiceUse"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["redshift.amazonaws.com"]
    }

    actions = [
      "kms:Decrypt",
      "kms:DescribeKey",
      "kms:Encrypt",
      "kms:GenerateDataKey*",
      "kms:ReEncrypt*",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["redshift.${var.aws_region}.amazonaws.com"]
    }
  }

  statement {
    sid    = "AllowRedshiftServiceGrants"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["redshift.amazonaws.com"]
    }

    actions   = ["kms:CreateGrant"]
    resources = ["*"]

    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["redshift.${var.aws_region}.amazonaws.com"]
    }
  }
}

resource "aws_s3_bucket" "data" {
  bucket              = "${local.name}-${random_id.bucket_suffix.hex}-data"
  object_lock_enabled = var.enable_object_lock

  tags = {
    Name = "${local.name}-data"
  }
}

resource "aws_s3_bucket_ownership_controls" "data" {
  bucket = aws_s3_bucket.data.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "data" {
  bucket                  = aws_s3_bucket.data.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "data" {
  bucket = aws_s3_bucket.data.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_object_lock_configuration" "data" {
  count  = var.enable_object_lock ? 1 : 0
  bucket = aws_s3_bucket.data.id

  rule {
    default_retention {
      # Compliance retention cannot be bypassed, including by the account root user.
      mode = "COMPLIANCE"
      days = var.object_lock_retention_days
    }
  }

  depends_on = [aws_s3_bucket_versioning.data]
}

resource "aws_s3_bucket_server_side_encryption_configuration" "data" {
  bucket = aws_s3_bucket.data.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.warehouse.arn
    }

    # Bucket keys reduce per-object KMS calls; IAM encryption-context conditions
    # therefore allow both the bucket ARN and object ARNs.
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "data" {
  # Only abandoned multipart uploads are cleaned up; retained object versions are
  # not expired by this rule.
  bucket = aws_s3_bucket.data.id

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

data "aws_iam_policy_document" "data_bucket" {
  statement {
    sid    = "DenyInsecureTransport"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions   = ["s3:*"]
    resources = [aws_s3_bucket.data.arn, "${aws_s3_bucket.data.arn}/*"]

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  statement {
    sid    = "ProtectIncomingVersionsFromDeletion"
    effect = "Deny"

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    actions = [
      "s3:DeleteObject",
      "s3:DeleteObjectVersion",
    ]
    resources = ["${aws_s3_bucket.data.arn}/incoming/sales/*"]
  }
}

resource "aws_s3_bucket_policy" "data" {
  bucket = aws_s3_bucket.data.id
  policy = data.aws_iam_policy_document.data_bucket.json
}
