# GitHub Actions, Docker, and Kubernetes

These integrations package the operations CLI. They do not emulate Redshift,
replace the S3/Lambda ingestion path, or deploy AWS infrastructure automatically.
Kubernetes runs finite operator Jobs, not a web service; a Deployment, Service,
Ingress, or readiness endpoint would be inappropriate for this CLI.

## GitHub Actions

Workflows live in this project's `.github/workflows` directory and use the
project root as their working directory/build context. They are ready for this
directory to be published as a standalone repository. The current Git root is
still above this project: GitHub will not discover these nested workflows until
this project becomes the repository root. Moving the workflow files does not
change the Git repository root.

`warehouse-ci.yml` runs on project pushes, pull requests, and manual dispatch:
Python 3.12/3.13 unit tests, Terraform formatting/offline validation, Docker image
build/container tests, Compose validation, and Kustomize rendering. It does not
use AWS credentials or apply Terraform. Rendering checks Kustomize composition;
server-side admission and runtime IAM still need testing against your cluster.

`warehouse-image.yml` is manually dispatched on the repository's default branch.
It builds and exercises a candidate image, then pushes that same image to
`ghcr.io/<lowercase-owner>/<lowercase-repository>/warehouse-cli:sha-<commit>`.
The run summary records the registry digest. Only that job has `packages: write`;
it uses `GITHUB_TOKEN`, not a committed registry password. Package publication
does not imply Kubernetes deployment. Set package visibility/pull permissions
deliberately and use an immutable digest for production.

Review third-party actions under your organization's policy and pin reviewed
action versions to immutable commit SHAs when required. CI does not run AWS-backed
SQL, capacity benchmarks, or Terraform apply. Promote infrastructure through a
separate approved workflow with OIDC and environment protections if needed.

## Docker / Compose

Docker Desktop must be running in Linux-container mode on Windows.

```powershell
docker compose build
docker compose run --rm cli --help
docker compose --profile test run --rm tests
New-Item -ItemType Directory -Force .\output | Out-Null
$out = (Resolve-Path .\output).Path
docker compose run --rm --volume "${out}:/output" cli sample --rows 10000 --output /output/sales.jsonl
```

The image runs as UID/GID 10001, drops unnecessary capabilities in Compose,
uses a read-only root filesystem and writable ephemeral `/tmp`, and only copies
source, SQL, declared dependencies, and tests. The Docker build allowlist excludes
Terraform state, local credentials, virtual environments, and local settings.
On Linux, provision any output bind directory writable by UID 10001; do not
make the container privileged/root just to write sample files.

For AWS commands, inherit region and Redshift connection variables from your
shell. The Compose definition forwards them but intentionally has no AWS keys
and mounts no host credentials by default.

```powershell
$awsConfig = Join-Path $HOME ".aws"
# A read-only credential/config mount is explicit and only for local development.
docker compose run --rm --volume "${awsConfig}:/tmp/.aws:ro" cli bootstrap
docker compose run --rm --volume "${awsConfig}:/tmp/.aws:ro" cli query /app/sql/quality/checks.sql --fail-on-rows
```

For AWS SSO, first authenticate on the host and ensure the read-only SSO token
cache is usable for the command's duration. Container-side refresh that requires
writing the read-only mount will fail. Never bake `.aws` or `.env` into an image.
Use workload identity on EKS instead of credential mounts. EC2 instance metadata
credential discovery is disabled in the image; web-identity credentials still work.

Dependencies follow the existing bounded `requirements.txt`; builds on different
days can resolve different versions. For audited releases, use an approved pinned
dependency set and base-image digest, then deploy the resulting image digest.

## Kubernetes / EKS

The base contains a restricted namespace, a service account, a connection ConfigMap,
and separate bootstrap and quality Jobs. Both are initially suspended, so applying
manifests never starts database operations without explicit activation. Jobs have
resource limits, no automatic retries, bounded execution time, and one-day cleanup.
`--fail-on-rows` makes the quality Job fail if any violation-only check returns
rows; ordinary `query` continues to print results without this gate.

Before applying, replace every `REPLACE_*` value in the EKS overlay and base
ConfigMap (or create a private, ignored local overlay with ConfigMap patches).
Use Terraform outputs for cluster/database/secret ARN; a secret ARN is a locator,
not a database password. Do not put passwords or AWS keys in a ConfigMap.
Configure the published image digest in the overlay with `digest: sha256:...`
instead of its example `newTag`. Private GHCR packages need an approved
`imagePullSecrets` configuration; create that Secret outside version control.

```powershell
kubectl kustomize .\kubernetes\overlays\eks
# After replacing placeholders and configuring AWS identity and image access:
kubectl apply -k .\kubernetes\overlays\eks
kubectl -n warehouse-ops patch job warehouse-bootstrap --type=merge --patch-file .\kubernetes\activate-job.yaml
kubectl -n warehouse-ops wait --for=condition=complete job/warehouse-bootstrap --timeout=3600s
kubectl -n warehouse-ops logs job/warehouse-bootstrap
```

Applying the overlay creates both suspended Jobs. Activate bootstrap first and
only activate quality after bootstrap succeeds. For established environments
bootstrap should be a deliberate migration/operator action, not part of every
release. A release controller must preserve that ordering; YAML resource order
is not an execution barrier.

```powershell
kubectl -n warehouse-ops patch job warehouse-quality --type=merge --patch-file .\kubernetes\activate-job.yaml
kubectl -n warehouse-ops wait --for=condition=complete job/warehouse-quality --timeout=1800s
kubectl -n warehouse-ops logs job/warehouse-quality
```

Job pod templates are immutable. To run a completed Job again, archive its logs,
then deliberately delete only that named Job and resubmit it (or submit a new
reviewed name). Do not delete the namespace as a rerun shortcut. Kubernetes
deadline/termination does not cancel an already submitted Data API statement;
use the statement IDs in logs and the existing incident/cancellation runbook.

### EKS identity and network

The overlay uses IAM roles for service accounts (IRSA). Replace the role annotation
and create its IAM trust relationship with your EKS OIDC provider: audience
`sts.amazonaws.com` and subject
`system:serviceaccount:warehouse-ops:warehouse-operator`. The EKS admission webhook
injects `AWS_ROLE_ARN`, `AWS_WEB_IDENTITY_TOKEN_FILE`, and its projected token.
The base has no default Kubernetes API token; the EKS overlay enables token
mounting for its identity flow. The service account has no Kubernetes RBAC grants.

The operator IAM role needs Data API ExecuteStatement, DescribeStatement and
GetStatementResult, plus GetSecretValue restricted to the selected secret (and
KMS decrypt if that secret uses a customer-managed key). Data API actions without
resource-level authorization require `Resource: "*"`. Database authorization
is separate: bootstrap needs DDL privileges; quality checks need SELECT on the
warehouse tables, so the reporting-only role cannot run these base-table checks.
The shared account/secret is an operator example; production should split
bootstrap-admin and quality-reader identities and their Jobs/ConfigMaps.
Do not grant the Lambda worker role to a Kubernetes service account.

Pods need HTTPS/DNS connectivity to regional STS, Secrets Manager, Redshift Data
API, and the image registry. On isolated EKS networks, provide appropriate VPC
endpoints/private routing and registry mirrors or an approved egress path.
The warehouse VPC endpoints provisioned by Terraform are not automatically
reachable from a separate Kubernetes VPC. No inbound Redshift SQL port is needed
for Data API operations. Configure cluster-specific network policies without
blocking identity/API endpoints.

Use server-side dry-run and admission checks in your target cluster before
promotion; installing manifests alone does not provision EKS or the IAM/OIDC role.
