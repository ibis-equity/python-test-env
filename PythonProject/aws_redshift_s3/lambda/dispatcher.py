"""Turn versioned S3 notifications in SQS into deterministic workflow executions.

Acknowledgement means a workflow was accepted, not that warehouse SQL succeeded.
Expected message/API failures use SQS partial-batch responses so other deliveries
can be acknowledged independently.
"""

import hashlib
import json
import logging
import os
from urllib.parse import unquote_plus

import boto3
from botocore.exceptions import ClientError

LOGGER = logging.getLogger(__name__)
LOGGER.setLevel(logging.INFO)


def load_identity(bucket, key, version_id):
    """Identify exact source bytes by bucket/key/version, rather than mutable key alone."""
    return hashlib.sha256(f"{bucket}\n{key}\n{version_id}".encode()).hexdigest()


def handler(event, context):
    """Validate notifications and report only failed SQS message IDs for redelivery."""
    client = boto3.client("stepfunctions")
    failures = []
    for message in event["Records"]:
        try:
            notification = json.loads(message["body"])
            if not isinstance(notification, dict):
                raise ValueError("SQS body must be an S3 notification object")
            if notification.get("Event") == "s3:TestEvent":
                # S3 emits this configuration probe without an ObjectCreated record list.
                continue
            records = notification.get("Records")
            if not isinstance(records, list) or not records:
                raise ValueError("SQS message contains no S3 records")
            for record in records:
                if not isinstance(record, dict):
                    raise ValueError("S3 record must be an object")
                event_name = record.get("eventName")
                if not isinstance(event_name, str) or not event_name.startswith("ObjectCreated:"):
                    raise ValueError("Only S3 ObjectCreated events are supported")
                source = record["s3"]
                if not isinstance(source, dict):
                    raise ValueError("S3 source must be an object")
                bucket_record, obj = source["bucket"], source["object"]
                if not isinstance(bucket_record, dict) or not isinstance(obj, dict):
                    raise ValueError("S3 bucket and object must be objects")
                bucket = bucket_record["name"]
                if not isinstance(obj["key"], str):
                    raise ValueError("S3 key must be a string")
                key = unquote_plus(obj["key"])  # S3 notifications URL-encode spaces as plus signs.
                version = obj.get("versionId")
                if bucket != os.environ["DATA_BUCKET"]:
                    raise ValueError("Unexpected source bucket")
                if not key.startswith("incoming/sales/") or not key.endswith(
                    (".json", ".jsonl", ".json.gz", ".jsonl.gz")
                ):
                    raise ValueError(f"Unsupported source key: {key}")
                if not isinstance(version, str) or not version or version == "null":
                    raise ValueError("A versioned S3 object is required")
                batch_id = load_identity(bucket, key, version)
                load = dict(bucket=bucket, key=key, version_id=version, batch_id=batch_id)
                try:
                    response = client.start_execution(
                        stateMachineArn=os.environ["STATE_MACHINE_ARN"],
                        name=batch_id,
                        input=json.dumps(load, sort_keys=True, separators=(",", ":")),  # Stable retry input.
                    )
                    LOGGER.info("execution_started batch_id=%s arn=%s", batch_id, response["executionArn"])
                except ClientError as error:
                    if error.response["Error"]["Code"] != "ExecutionAlreadyExists":
                        raise
                    # An existing failed execution is not restarted; use explicit operator replay.
                    LOGGER.info("execution_already_exists batch_id=%s", batch_id)
        except (ClientError, ValueError, KeyError, TypeError):
            # One SQS message can contain several records; retrying it may revisit accepted ones.
            LOGGER.exception("dispatch_failed message_id=%s", message["messageId"])
            failures.append({"itemIdentifier": message["messageId"]})
    return {"batchItemFailures": failures}
