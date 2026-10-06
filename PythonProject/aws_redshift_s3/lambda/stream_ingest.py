"""Land Kinesis and Amazon MSK Lambda batches as replay-safe JSON Lines.

Broker acknowledgement follows S3 persistence, not Redshift commit. Retries with
different batch boundaries may overlap; downstream snapshot ELT handles repeated
lines. Invalid input raises before any part of a batch is landed.
"""

import base64
import hashlib
import json
import logging
import os

import boto3
from botocore.exceptions import ClientError

LOGGER = logging.getLogger(__name__)
LOGGER.setLevel(logging.INFO)
FIELDS = {
    "order_id", "line_id", "order_timestamp", "customer_id", "customer_name",
    "customer_region", "product_id", "product_name", "category", "quantity",
    "unit_price", "discount_amount", "updated_at",
}


def reject_constant(value):
    """Reject Python JSON extensions such as NaN that are outside the wire contract."""
    raise ValueError(f"Non-finite JSON number: {value}")


def unique_keys(pairs):
    """Reject duplicate properties before json.loads can silently retain the last value."""
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"Duplicate JSON field: {key}")
        result[key] = value
    return result


def decode_sales(encoded):
    """Decode one Lambda transport value; leave SQL types and business rules to ELT."""
    payload = base64.b64decode(encoded, validate=True).decode("utf-8")
    row = json.loads(payload, parse_constant=reject_constant, object_pairs_hook=unique_keys)
    if not isinstance(row, dict) or set(row) != FIELDS:
        raise ValueError("Stream value must be one sales object with exactly the staging fields")
    # bool is a Python integer subtype but is not a valid warehouse number.
    if any(value is None or isinstance(value, (dict, list, bool)) for value in row.values()):
        raise ValueError("Sales fields must be non-null scalar strings or numbers")
    return row


def decode_batch(event):
    """Normalize supported events into a source label, content identity, bytes, and count."""
    rows = []
    if event.get("eventSource") == "aws:kafka":
        source = event["eventSourceArn"]
        records = event["records"]
        for partition in sorted(records):
            for record in records[partition]:
                if record.get("value") is None:
                    raise ValueError("Kafka tombstones are outside the sales snapshot contract")
                identity = [source, record["topic"], record["partition"], record["offset"]]
                rows.append((identity, decode_sales(record["value"])))
        kind = "kafka"
    else:
        for record in event["Records"]:
            if record["eventSource"] != "aws:kinesis":
                raise ValueError("Unsupported stream event source")
            identity = [record["eventSourceARN"], record["eventID"],
                        record["kinesis"]["sequenceNumber"]]
            rows.append((identity, decode_sales(record["kinesis"]["data"])))
        kind = "kinesis"
    if not rows:
        raise ValueError("Empty stream batch")
    # Canonical ordering is for retry identity, not numeric offset or business-time ordering.
    rows.sort(key=lambda item: json.dumps(item[0], separators=(",", ":")))
    body = "".join(
        json.dumps(row, sort_keys=True, separators=(",", ":"), allow_nan=False) + "\n"
        for _, row in rows
    ).encode()
    positions = json.dumps([identity for identity, _ in rows], separators=(",", ":")).encode()
    digest = hashlib.sha256(positions + b"\n" + body).hexdigest()  # Include both positions and content.
    return kind, digest, body, len(rows)


def handler(event, context):
    """Conditionally land a whole batch and verify duplicate writes without overwriting."""
    kind, digest, body, count = decode_batch(event)
    bucket = os.environ["DATA_BUCKET"]
    key = f"incoming/sales/{kind}/{digest}.jsonl"
    body_hash = hashlib.sha256(body).hexdigest()
    s3 = boto3.client("s3")
    try:
        response = s3.put_object(
            Bucket=bucket, Key=key, Body=body, ContentType="application/x-ndjson",
            Metadata={"sha256": body_hash}, IfNoneMatch="*",  # Preserve the first object's version.
            ChecksumSHA256=base64.b64encode(hashlib.sha256(body).digest()).decode(),
        )
    except ClientError as error:
        if error.response["Error"]["Code"] not in {"PreconditionFailed", "412"}:
            raise
        # Only an existing identical batch is success; authorization/transient errors propagate.
        existing = s3.head_object(Bucket=bucket, Key=key)
        if existing.get("Metadata", {}).get("sha256") != body_hash:
            raise ValueError("Existing stream batch object has conflicting content") from error
        response = existing
    version = response.get("VersionId")
    if not version or version == "null":
        raise RuntimeError("Streaming landing bucket must have versioning enabled")
    LOGGER.info("stream_landed source=%s records=%s key=%s version=%s", kind, count, key, version)
    return {"bucket": bucket, "key": key, "version_id": version, "records": count}
