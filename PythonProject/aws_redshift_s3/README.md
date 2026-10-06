# Amazon Redshift + S3 analytical warehouse

A deployable provisioned-Redshift reference project for retail sales analytics.
It includes infrastructure, version-aware ingestion, transactional ELT, dimensional
models, analytical SQL, access roles, and operational/performance runbooks. It is
an enterprise-oriented starting point, not a claim of production certification or
measured throughput. No AWS resources are deployed by creating these files.

For the complete architecture, module reference, data dictionary, and operating
walkthroughs, open [the detailed HTML project handbook](docs/project-handbook.html)
in a browser. It is self-contained, works offline, and includes print styling.

## Architecture

```mermaid
flowchart LR
    Producer --> S3["S3 incoming/sales (versioned, encrypted)"]
    S3 --> Queue["SQS + dead-letter queue"]
    Queue --> Dispatcher["Dispatcher Lambda"]
    Dispatcher --> Workflow["Step Functions Standard"]
    Workflow --> Worker["Worker Lambda: submit / status"]
    Worker --> Snapshot["Immutable-version snapshot + COPY manifest"]
    Worker --> API["Redshift Data API"]
    Snapshot --> Warehouse["Private provisioned Redshift"]
    API --> Warehouse
    Warehouse --> Reports["Star schema / views / analytical queries"]
```

Lambda handles orchestration, not row-by-row large-data transformations. Redshift
executes COPY and ELT in one Data API batch transaction. Step Functions polls the
statement, so queries can outlive Lambda. A source version determines the batch
identity; a locked load-history ledger prevents successful batches from being
applied twice. S3/SQS are at-least-once, not exactly-once transports.

| Location | Purpose |
|---|---|
| `infrastructure` | Terraform: VPC, private Redshift, KMS, S3, IAM, SQS, Lambda, Step Functions, alarms, WLM |
| `lambda` | Event dispatch, exact-version snapshot, manifest COPY, asynchronous status |
| `sql\001_schema.sql` | Physical schemas, tables, distribution, sorting, encodings |
| `sql\002_load_sales.sql` | Atomic validation, deduplication, dimension/fact loading, batch audit |
| `sql\003_reporting.sql` | Reporting views and aggregates |
| `sql\performance`, `sql\quality`, `sql\access` | Diagnostics, maintenance, assertions, access setup |
| `docs` | Conceptual/logical/physical models and operations/tuning guidance |
| `main.py`, `warehouse` | Bootstrap, sample generation, SQL execution, status, replay CLI |
| `tests` | Offline ingestion and utility tests |
| `Dockerfile`, `compose.yaml` | Non-root operations CLI container and local container execution |
| `kubernetes` | Kustomize base and EKS overlay for bootstrap/quality Jobs |
| `lambda\stream_ingest.py`, `infrastructure\streaming.tf` | Optional Kinesis / existing Amazon MSK micro-batch ingestion |

## Prerequisites

Python 3.12+, Terraform 1.6+, AWS CLI v2, and an authenticated AWS profile with
deployment permissions. The managed-master-password feature must be available in
your region. The baseline is a multi-node RA3 cluster: **it incurs substantial
ongoing cost**, including idle time. Review node sizing, snapshots, log retention,
and your organization's network/security requirements before applying.
Private interface endpoints also incur hourly and data-processing charges.
Object Lock is disabled by default; opt-in COMPLIANCE retention is irreversible
for protected versions. The cluster has Terraform `prevent_destroy` enabled.

```powershell
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
aws sts get-caller-identity
Set-Location infrastructure
Copy-Item terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars for your account, region, naming, sizing, and alert email.
terraform init
terraform plan -out warehouse.tfplan
# Only after reviewing the plan:
terraform apply warehouse.tfplan
Set-Location ..
```

Use an encrypted, access-controlled remote Terraform backend with locking for
shared environments; local state is only a bootstrap convenience. Never commit
state, real variable files, credentials, or data. Confirm any SNS email
subscription after deployment.

## Bootstrap before uploading data

The CLI uses the AWS credential chain; no embedded credentials or `.env` loader.
Set `AWS_PROFILE` / `AWS_DEFAULT_REGION` as needed. Data API avoids opening a
public SQL endpoint.

```powershell
$env:REDSHIFT_CLUSTER_ID = terraform -chdir=infrastructure output -raw cluster_id
$env:REDSHIFT_DATABASE = terraform -chdir=infrastructure output -raw database
$env:REDSHIFT_SECRET_ARN = terraform -chdir=infrastructure output -raw secret_arn
$bucket = terraform -chdir=infrastructure output -raw data_bucket
.\.venv\Scripts\python.exe main.py bootstrap
.\.venv\Scripts\python.exe main.py sample --rows 10000 --output sales.jsonl
aws s3 cp .\sales.jsonl "s3://$bucket/incoming/sales/demo.jsonl"
```

Apply only the numbered SQL bootstrap files automatically. Administrative role,
quality, and performance scripts are deliberate operator actions, not part of
every ingestion. Bootstrap is restartable but is not a migration framework:
`CREATE TABLE IF NOT EXISTS` does not evolve an existing schema. Use reviewed,
versioned migrations for later physical model changes.

The initial worker uses the managed admin secret so schema bootstrap and loading
work without external password provisioning. **Before production, use a dedicated
loader database identity and secret**, grant only the required objects, restrict
who can modify Lambda/state-machine definitions, and revoke administrative secret
access from the worker. See the access SQL and operations runbook.

## Input contract

UTF-8 newline-delimited JSON, optionally gzip, under `incoming/sales/`, with
extensions `.json`, `.jsonl`, `.json.gz`, or `.jsonl.gz`. Each file must be nonempty,
versioned, and at most 5 GiB (the single-copy API limit). Do not upload a JSON array.
Names are case-sensitive and map directly to `staging.sales`.

```json
{"order_id":"ORD-1","line_id":1,"order_timestamp":"2025-01-01T12:00:00","customer_id":1,"customer_name":"Customer 1","customer_region":"East","product_id":10,"product_name":"Desk","category":"Office","quantity":2,"unit_price":"100.00","discount_amount":"10.00","updated_at":"2025-01-01T12:01:00"}
```

All timestamps are UTC without an offset; all monetary amounts are USD decimal
values. Grain: one current order line (`order_id`, `line_id`). Customer/product
attributes use Type 1 history. A later `updated_at` corrects a line; older snapshots
cannot overwrite it. Returns, deletes, currency conversion, and Type 2 customer
history are intentionally outside this contract. Invalid loads roll back rather
than quietly drop data. See `docs\data-models.md` for conflict rules.

## Reporting and operations

```powershell
.\.venv\Scripts\python.exe main.py query .\sql\quality\checks.sql
# Select a reporting or performance SQL file from the project:
Get-ChildItem .\sql -Recurse -Filter *.sql
.\.venv\Scripts\python.exe main.py status <statement-id>
.\.venv\Scripts\python.exe -m unittest discover -s tests -v
```

The query CLI prints paginated Data API column metadata and typed records. Use a
BI connection for interactive dashboards and UNLOAD to encrypted S3 for large
exports rather than routing bulk results through the CLI.

Read `docs\operations.md` for failure recovery, alerts, retention, backups, and
promotion; `docs\performance.md` for query tuning, DISTKEY/SORTKEY evaluation,
Auto WLM, VACUUM/ANALYZE, compression, and a reproducible benchmarking workflow.
AWS-backed SQL execution and workload capacity must be evaluated in your account.

## CI and container operations

GitHub Actions workflows in `.github\workflows` run project CI and provide
manual GHCR image publication. Docker/Compose package the CLI; Kubernetes runs
bootstrap and quality-check Jobs with an EKS IRSA overlay. They do not replace
AWS-managed Redshift or Lambda.

The workflows assume this project is the repository root. In the current parent
Git repository, GitHub will not discover them at this nested location; publish
this project as its own repository to activate them.

See `docs\containers-and-ci.md` for commands, image publication, identity setup,
and first-run ordering. Configure the image, connection values, and IAM role
before applying Kubernetes manifests. Use `query --fail-on-rows` for quality gates.

## Kafka and Kinesis

Optional Lambda consumers land Kinesis Data Streams and Amazon MSK Kafka
micro-batches in S3, reusing the same validated COPY/ELT pipeline. Terraform can
provision an on-demand Kinesis stream or connect to an existing provisioned MSK
cluster. Both are disabled by default. See `docs\streaming.md` for event formats,
authentication/network prerequisites, retry/retention behavior, and activation.
