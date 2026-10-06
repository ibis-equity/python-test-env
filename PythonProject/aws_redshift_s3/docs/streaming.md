# Kafka and Amazon Kinesis streaming

Both streaming sources land bounded JSON Lines micro-batches in the existing
versioned S3 bucket. S3 notifications then use the same SQS, Step Functions,
Redshift COPY, quality validation, and transactional ELT as file uploads.
This is micro-batch streaming, not native Redshift streaming materialized views.

```text
Kinesis Data Streams (new, optional) ----+
                                       +--> stream_ingest Lambda --> S3 incoming/sales
Amazon MSK Kafka (existing, optional) ---+                              |
                                                                      v
                                                existing validated warehouse pipeline
```

## Event contract

Each Kinesis record's data or Kafka message's value is a UTF-8 JSON object with
exactly the 13 fields documented in `README.md`. Lambda's event source mapping
base64-encodes that value; producers send normal JSON bytes, not pre-base64 JSON.
Use string decimal amounts to preserve financial precision. No envelope, array,
CDC tombstone, delete, refund, or schema-registry binary format is supported.
Kafka keys/headers and Kinesis partition keys are transport metadata, not sales
fields. Use a stable business key for producer partitioning, and `updated_at`
for version ordering; broker arrival order does not override source timestamps.

The adapter rejects invalid base64/UTF-8/JSON, duplicate JSON property names,
missing/extra fields, nulls, nested values, booleans, and non-finite numbers. The
warehouse remains responsible for SQL types, lengths, decimal scales, business
rules, equal-timestamp conflicts, and newer-only snapshots. A value accepted
by the adapter can still fail warehouse validation; inspect workflow failures.
Payloads are never logged by the adapter.

Source ARN, shard/partition positions and canonical payload content determine an
S3 object key under `incoming/sales/kinesis/` or `incoming/sales/kafka/`.
Conditional `PutObject` prevents retrying the same batch from creating a new
object version; an existing object's hash metadata is checked explicitly.
Different batch boundaries can produce overlapping files on retries. The
warehouse current-snapshot rules handle duplicate/older lines; this is
at-least-once ingestion, not transactional exactly-once across broker/S3/Redshift.

## Kinesis setup

Enable the feature in your ignored `infrastructure\terraform.tfvars`:

```hcl
enable_kinesis = true
```

Review/apply Terraform normally. This provisions an on-demand, KMS-encrypted
Kinesis stream with seven-day retention, a landing Lambda, a source mapping,
failure queue and alarms. Optional streaming resources are disabled by default.
They use a separate IAM role with no Redshift/secret privileges.

The source mapping starts at TRIM_HORIZON, buffers up to 500 records or 30
seconds (subject to Lambda's event payload limits), and retries/bisects failed
batches. After ten retries or a one-day record age, discarded-batch metadata goes
to the failure queue. **SQS failure destinations do not contain the original
record payloads**: recover them from the still-retained stream using the shard
and sequence range, correct the issue, and republish or land a reviewed JSONL
file. Alarm response must occur inside stream retention; increasing retries
alone is not a data recovery strategy. Configure failure-destination delivery
monitoring and a longer retention if your incident SLA requires it.

Publish a single generated sample record using AWS CLI:

```powershell
.\.venv\Scripts\python.exe main.py sample --rows 1 --output sales.jsonl
$stream = terraform -chdir=infrastructure output -raw kinesis_stream_name
aws kinesis put-record --stream-name $stream --partition-key customer-1 `
    --data fileb://sales.jsonl
```

The producer identity needs `kinesis:PutRecord`/`PutRecords` on this stream and
the applicable KMS key permissions. Consumer role permissions are not producer
permissions. Provision producer access explicitly in your organization.

Terraform adds IteratorAge, landing errors, failure-queue depth, and failure-
destination delivery alarms. Confirm the SNS subscription to receive alerts;
without `alarm_email` these alarms have no notification action.

## Kafka / Amazon MSK setup

This project connects to an **existing provisioned MSK cluster** in the same AWS
account/region as the stack; it does not
create brokers or a topic. Self-managed Kafka, MSK Serverless, schema registry,
and a standalone Kubernetes Kafka consumer are not configured by these resources.
Use the brokers' normal producer tooling with JSON message values.

```hcl
msk_cluster_arn = "arn:aws:kafka:us-east-1:123456789012:cluster/your-cluster/your-cluster-uuid"
msk_topic       = "sales"
# Optional SASL/SCRAM instead of IAM authentication:
# msk_scram_secret_arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:AmazonMSK_sales-..."
```

With no SCRAM secret, the mapping uses MSK IAM authentication and its role has
cluster-connect, topic-read and consumer-group permissions scoped to those
resources. The consumer group is `<project>-<environment>-sales`. Ensure the
cluster supports IAM authentication and its resource policy allows this role
when required. With SCRAM, associate a valid `AmazonMSK_` secret containing
`username` and `password` with the cluster, configure topic/group ACLs, and
allow the secret's customer-managed KMS key to be decrypted by the landing role.
Terraform reads secret metadata/key ID, not secret values.

The topic must already exist. A reused consumer group resumes committed offsets;
TRIM_HORIZON only governs a group without committed offsets. Do not share this
group with an unrelated consumer or assume redeploying resets offsets. Batch
size/window match Kinesis but Kafka's failure/retry behavior is different:
failed invocations retry and can block a partition until resolved/retention
expires. There is no configured Kafka discard destination or retry cutoff.
Monitor Kafka consumer lag and mapping state in addition to Lambda errors.
An OffsetLag alarm defaults to 10,000 records over two five-minute periods;
tune this record-count threshold for your traffic (it is not a time/freshness SLO).

### Broker network prerequisites

Lambda's MSK poller creates network interfaces in the broker VPC. The landing
Lambda itself does not need VPC attachment because it only writes S3.
Before enabling the mapping, configure the existing MSK broker security group
for Lambda's poller, including AWS's required self-referencing broker-port and
HTTPS rules, DNS, and an approved NAT or interface endpoints for Lambda, STS
and Secrets Manager. The warehouse VPC's endpoints are not automatically shared
with the broker VPC. These externally owned network/ACL changes are intentionally
not made by this Terraform stack. Check AWS's Lambda/MSK networking instructions
for your authentication mode before applying.

## Operations, scale, and containers

Bootstrap the database before enabling producers. Streaming success means the
S3 batch was persisted, not that Redshift has committed it. Use workflow and
warehouse quality monitoring to measure end-to-end freshness; batch window and
polling add latency. Failed warehouse files remain in S3 for reviewed recovery.
Do not advance past corrupt broker records without recording/recovering them.

The existing Docker/CI tests include the stream adapter. Kubernetes still runs
warehouse operator Jobs; the stream consumers run as AWS Lambda event mappings,
not as Kubernetes Deployments. Neither a local broker nor Kinesis emulator is
started by Compose.

Every micro-batch starts a warehouse workflow. The ledger lock still serializes
writes; high shard/partition counts can overwhelm COPY/workflow capacity.
Measure end-to-end throughput and API quotas, tune shard/partition counts and
batch size/window, and consider larger reviewed multi-file batches for enterprise
volume rather than treating these defaults as a throughput guarantee.
Exercise duplicate batches, changed batch boundaries, poison events, KMS/S3
denials, consumer outages, retention expiration and out-of-order corrections
before production promotion.
