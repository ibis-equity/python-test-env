# Operations and production readiness

## Ingestion lifecycle

1. A producer writes an immutable logical shard to `incoming/sales/`. Bucket
   versioning preserves the exact content even if the key is overwritten.
2. S3 sends ObjectCreated events to SQS. Lambda returns per-message failures,
   allowing poison messages to reach the DLQ without retrying successful messages.
3. The dispatcher derives SHA-256 of bucket, decoded key, and version separated
   by newlines. The deterministic Step Functions execution name deduplicates
   deliveries within its execution-name retention window.
4. The worker copies that exact version to a batch-specific snapshot and creates
   a mandatory single-object COPY manifest. Normal event producers cannot write
   snapshots/manifests; reserve those prefixes for the worker.
5. Data API executes temporary staging, COPY, and `etl.load_sales` in one
   transaction. A load-history lock serializes warehouse writers. Validation,
   current-row merges, and the success ledger commit together.
6. Step Functions polls without holding a Lambda invocation. FINISHED succeeds;
   FAILED/ABORTED fails with the Redshift error.

Polling is once per minute, limiting API cost and execution-history growth within
the one-day workflow timeout. This adds up to a minute of completion-detection
latency; warehouse data commits independently of the poll.

Queue delivery completion means the workflow was accepted, **not** that the
warehouse load succeeded. Alarm on workflow failures and timeouts as well as
queue/DLQ depth and Lambda errors. Correlate batch ID, execution ARN, statement ID,
and load history. Do not place customer records in logs.

## Failure recovery

Malformed messages, unsupported file formats, unversioned objects, and dispatch
API failures are logged and retried by SQS. Inspect the DLQ, correct the source or
permissions, then use SQS's supported redrive operation. Replaying a notification
for an already-started execution does not restart a failed workflow.

For a COPY/ELT failure, inspect Step Functions and the Data API error; use
`SYS_LOAD_ERROR_DETAIL` for load errors where your database identity has access.
Correct the underlying SQL, access, or source issue first. Bad data should be
reuploaded as a corrected new S3 version, producing a new batch.

To retry the **same valid source version** after fixing a transient operational
problem, use an operator-controlled new attempt:

```powershell
$workflow = terraform -chdir=infrastructure output -raw state_machine_arn
.\.venv\Scripts\python.exe main.py replay --bucket $bucket `
    --key incoming/sales/demo.jsonl --version-id <original-version-id> `
    --state-machine-arn $workflow
```

This uses a new execution name and Data API client token but retains the original
warehouse batch identity. A successful original load therefore remains a no-op.
Reusing the original Data API token can return its cached failed statement
(token retention is eight hours), so simply redriving a failed polling state is
not equivalent to resubmitting a load. Preserve exact source versions until the
incident is resolved.

If a workflow times out, a Data API statement might still be running: orchestration
timeout does not cancel SQL. Inspect/cancel it explicitly before replaying. Use
`aws redshift-data cancel-statement --id <id>` only after determining impact.
DDL/bootstrap errors can leave earlier statements committed; fix and rerun the
idempotent bootstrap. Schema migrations require their own review and rollback plan.

## Permissions and network

The cluster resides in private subnets with no public SQL ingress. VPC-attached
Lambdas use private Step Functions, Redshift Data API, Secrets Manager, and Logs
endpoints, with an S3 gateway endpoint and no NAT/internet route. Direct BI
clients need an approved VPN/private network path and restricted security-group
ingress (not shipped as a permissive default). TLS is required.

The COPY IAM role only reads warehouse manifests/snapshots and decrypts the data
key. Worker IAM accesses source versions, writes snapshots/manifests, calls the
Data API, and reads the configured secret. Dispatcher only starts its workflow.
Limit producer roles to `PutObject` on `incoming/sales/`, necessary KMS actions,
and no delete/version deletion or writes to internal prefixes.

Initial deployment uses the managed Redshift master secret for simplicity.
Production promotion requires a separate service database identity and secret;
change worker secret ARN/environment and IAM together. Run the grants in
`sql\access`, grant the loader role to that identity, and revoke master-secret
access from worker IAM. The loader must own maintenance-target objects or receive
Redshift's appropriate maintenance permissions where applicable. Do not grant
ownership/admin rights to BI readers. Reporting users should use the reporting
role, not the loader credential; configure their query group as `reporting`.

Redshift grants and AWS IAM are separate permission planes. Do not assume
`redshift-data:*` creates a least-privilege database user. Superuser diagnostic
visibility can expose other users' SQL; keep administrative reports restricted.
For regulated data add tested masking/row-level policies, governed catalogs,
access reviews, and organization-specific retention controls.

## Scale and service limits

Each execution loads one shard; COPY internally parallelizes the file where the
format permits, but a single gzip file is not splittable. For sustained enterprise
volume, upstream producers should shard with appropriately sized uncompressed
JSON Lines, or introduce a reviewed multi-file/Parquet batch contract. This project
does not silently treat a mutable S3 prefix as a batch. One batch per shard incurs
workflow, API, and COPY overhead. Measure representative load throughput before
choosing shard size; row count is not a capacity guarantee.

The ledger lock provides correctness by serializing dimension/fact changes, so
write throughput is bounded by transaction duration. Increase batching before
increasing dispatcher concurrency. Monitor queued transactions and Redshift Data
API limits (active statements, request rate, SQL size, duration), as well as Lambda,
SQS, and Step Functions quotas. Configure per-environment concurrency limits,
admission control, and upstream backpressure based on measured capacity.

## Backup, retention, deployment

Redshift automated snapshots and a retained final snapshot protect the baseline.
Practice restoring into an isolated cluster and reconfiguring COPY/BI access;
define business RPO/RTO from measured exercises. Protect Terraform state in an
encrypted remote backend with locking and audited access. Review every plan;
store per-environment state separately and promote SQL changes through nonprod.

S3 lifecycle expiration can destroy raw replay sources. Align raw/noncurrent
version, snapshot, manifest, database load-history, and legal-hold retention:
never expire a source required for unresolved loads. Keep the ledger for the full
replay horizon. Configure CloudWatch retention without logging payloads, alert
delivery, cost budgets, snapshot cleanup, and restore runbooks.

Do not run `terraform destroy` against a production warehouse as routine cleanup.
Inspect deletion protection, nonempty/versioned buckets, retained snapshots, and
KMS key deletion policies before any decommission. Deleting or losing access to an
encryption key can render retained backups unreadable; automatic KMS rotation
preserves access to data encrypted with earlier key material.

By default no completed-object expiration or Object Lock is configured. The
bucket policy explicitly denies deletion of incoming sales objects/versions;
decommission requires a reviewed policy change. `enable_object_lock = true`
additionally enables bucket-wide COMPLIANCE retention (365 days by default).
This is an opt-in legal/operational decision: existing protected versions cannot
be deleted early, even by root, and disabling Terraform configuration does not
release their retention. It applies to snapshots/manifests as well as raw data.
