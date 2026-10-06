"""Snapshot an exact S3 version and submit or inspect transactional Redshift ELT.

SQL runs asynchronously: the Step Functions caller polls in separate invocations,
so Lambda does not wait for COPY or transformations to finish.
"""

import hashlib
import json
import logging
import os
import re

import boto3

LOGGER = logging.getLogger(__name__)
LOGGER.setLevel(logging.INFO)
MAX_COPY_BYTES = 5 * 1024 ** 3  # Single-request CopyObject cannot handle larger source shards.


def literal(value):
    """Quote a validated string for SQL literals used where COPY cannot bind parameters."""
    return "'" + value.replace("'", "''") + "'"


def submit(load):
    """Validate workflow input, persist its snapshot/manifest, and return a statement ID."""
    bucket, key, version = load["bucket"], load["key"], load["version_id"]
    batch_id = load["batch_id"]
    expected = hashlib.sha256(f"{bucket}\n{key}\n{version}".encode()).hexdigest()
    if (
        bucket != os.environ["DATA_BUCKET"]
        or not key.startswith("incoming/sales/")
        or not key.endswith((".json", ".jsonl", ".json.gz", ".jsonl.gz"))
        or not version or version == "null" or batch_id != expected
    ):
        raise ValueError("Invalid load identity or source")
    copy_role = os.environ["COPY_ROLE_ARN"]
    if not re.fullmatch(r"arn:aws(?:-us-gov|-cn)?:iam::\d{12}:role/[A-Za-z0-9_+=,.@/\-]+", copy_role):
        raise ValueError("Invalid COPY role ARN")
    attempt = load.get("attempt_token")
    if attempt is not None and (
        not isinstance(attempt, str) or not re.fullmatch(r"[0-9a-f]{32}", attempt)
    ):
        raise ValueError("Invalid replay attempt token")
    # A failed cached Data API request needs a new attempt token, not a new ledger identity.
    client_token = (
        hashlib.sha256(f"{batch_id}\n{attempt}".encode()).hexdigest()
        if attempt is not None else batch_id
    )
    s3 = boto3.client("s3")
    head = s3.head_object(Bucket=bucket, Key=key, VersionId=version)
    if not 0 < head["ContentLength"] <= MAX_COPY_BYTES:
        raise ValueError("Each input shard must be nonempty and <= 5 GiB")
    snapshot = f"snapshots/{batch_id}/sales.json" + (".gz" if key.endswith(".gz") else "")
    # Retrying copies identical source bytes; COPY never reads the producer's mutable key.
    s3.copy_object(
        Bucket=bucket, Key=snapshot,
        CopySource={"Bucket": bucket, "Key": key, "VersionId": version},
        MetadataDirective="COPY",
    )
    manifest = f"manifests/{batch_id}.json"
    s3.put_object(
        Bucket=bucket, Key=manifest, ContentType="application/json",
        Body=json.dumps({"entries": [{
            "url": f"s3://{bucket}/{snapshot}", "mandatory": True,  # Missing input must fail COPY.
        }]}).encode(),
    )
    # BatchExecuteStatement shares one session and transaction across staging, COPY, and CALL.
    sql = [
        "SET query_group TO 'etl'",
        "CREATE TEMP TABLE stage_sales (LIKE staging.sales)",
        f"COPY stage_sales FROM {literal(f's3://{bucket}/{manifest}')} "
        f"IAM_ROLE {literal(copy_role)} MANIFEST FORMAT AS JSON 'auto' "
        "DATEFORMAT 'auto' TIMEFORMAT 'auto'" + (" GZIP" if key.endswith(".gz") else ""),
        f"CALL etl.load_sales({literal(batch_id)}, {literal(f's3://{bucket}/{key}')})",
    ]
    response = boto3.client("redshift-data").batch_execute_statement(
        ClusterIdentifier=os.environ["REDSHIFT_CLUSTER_ID"],
        Database=os.environ["REDSHIFT_DATABASE"],
        SecretArn=os.environ["REDSHIFT_SECRET_ARN"],
        Sqls=sql, ClientToken=client_token, StatementName=f"sales-{batch_id}",
    )
    LOGGER.info("load_submitted batch_id=%s statement_id=%s", batch_id, response["Id"])
    return {"statement_id": response["Id"], "batch_id": batch_id}


def handler(event, context):
    """Expose the two workflow actions and surface terminal SQL errors without swallowing them."""
    if event["action"] == "submit":
        return submit(event["load"])
    if event["action"] == "status":
        response = boto3.client("redshift-data").describe_statement(Id=event["statement_id"])
        result = {"statement_id": response["Id"], "status": response["Status"]}
        if response["Status"] in {"FAILED", "ABORTED"}:
            result["error"] = response.get("Error") or f"Redshift statement {response['Status']}"
            LOGGER.error("load_failed statement_id=%s error=%s", response["Id"], result["error"])
        return result
    raise ValueError(f"Unsupported action: {event['action']}")
