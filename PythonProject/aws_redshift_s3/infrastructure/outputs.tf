# Stable identifiers and endpoints for downstream configuration and operations.
output "data_bucket" {
  description = "Versioned, KMS-encrypted input and snapshot bucket; Object Lock is opt-in."
  value       = aws_s3_bucket.data.bucket
}

output "cluster_id" {
  description = "Private provisioned RA3 cluster identifier."
  value       = aws_redshift_cluster.warehouse.cluster_identifier
}

output "secret_arn" {
  description = "Redshift-managed administrator secret ARN."
  value       = aws_redshift_cluster.warehouse.master_password_secret_arn
}

output "copy_role_arn" {
  description = "Least-privilege Redshift COPY role ARN."
  value       = aws_iam_role.copy.arn
}

output "state_machine_arn" {
  description = "Standard sales-load Step Functions state machine ARN."
  value       = aws_sfn_state_machine.sales_load.arn
}

output "queue_url" {
  description = "SQS sales-ingestion queue URL."
  value       = aws_sqs_queue.ingest.url
}

output "database" {
  description = "Initial Redshift database name."
  value       = aws_redshift_cluster.warehouse.database_name
}
