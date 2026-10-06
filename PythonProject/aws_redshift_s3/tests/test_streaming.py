"""Offline stream-event fixtures and atomic S3 landing/retry contract checks.

Kafka/Kinesis payloads mimic Lambda event envelopes; no broker or stream is
started. The dispatcher integration test checks the boundary into existing ELT.
"""

import base64
import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from botocore.exceptions import ClientError

from warehouse.sample import generate_sales

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("stream_ingest", ROOT / "lambda" / "stream_ingest.py")
stream = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stream)


class StreamingTests(unittest.TestCase):
    """Check both transport formats and distinguish verified duplicates from storage failures."""

    def setUp(self):
        """Use the shared sample generator to keep event fixtures aligned with sales fields."""
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "sales.jsonl"
            generate_sales(path, 1)
            self.row = json.loads(path.read_text())
        self.value = base64.b64encode(json.dumps(self.row).encode()).decode()  # Lambda's wire envelope.

    def kinesis(self):
        """Provide shard/sequence identity with Kinesis's eventSourceARN spelling."""
        return {"Records": [{
            "eventSource": "aws:kinesis", "eventSourceARN": "arn:stream",
            "eventID": "shardId-000:1",
            "kinesis": {"sequenceNumber": "1", "data": self.value},
        }]}

    def kafka(self):
        """Provide MSK's partition-grouped records and eventSourceArn spelling."""
        return {"eventSource": "aws:kafka", "eventSourceArn": "arn:cluster",
                "records": {"sales-0": [
                    {"topic": "sales", "partition": 0, "offset": 12, "value": self.value},
                ]}}

    def test_both_sources_have_same_sales_contract(self):
        for event, expected in ((self.kinesis(), "kinesis"), (self.kafka(), "kafka")):
            kind, digest, body, count = stream.decode_batch(event)
            self.assertEqual(kind, expected)
            self.assertEqual(len(digest), 64)
            self.assertEqual(count, 1)
            self.assertEqual(json.loads(body), self.row)

    def test_source_offset_changes_batch_identity(self):
        event = self.kafka()
        old = stream.decode_batch(event)[1]
        event["records"]["sales-0"][0]["offset"] += 1
        self.assertNotEqual(old, stream.decode_batch(event)[1])

    def test_record_order_does_not_change_identity(self):
        event = self.kafka()
        event["records"]["sales-0"].append(
            {"topic": "sales", "partition": 0, "offset": 13, "value": self.value}
        )
        original = stream.decode_batch(event)
        event["records"]["sales-0"].reverse()
        self.assertEqual(original, stream.decode_batch(event))

    def test_invalid_payloads_fail(self):
        for payload in ("[]", "{}", '{"quantity": NaN}', '{"a":1,"a":2}'):
            with self.assertRaises(ValueError):
                stream.decode_sales(base64.b64encode(payload.encode()).decode())
        with self.assertRaises(ValueError):
            stream.decode_sales("not-base64")

    def test_tombstone_and_empty_batch_fail(self):
        event = self.kafka()
        event["records"]["sales-0"][0]["value"] = None
        with self.assertRaises(ValueError):
            stream.decode_batch(event)
        with self.assertRaises(ValueError):
            stream.decode_batch({"Records": []})

    @patch.dict(os.environ, {"DATA_BUCKET": "warehouse"})
    @patch.object(stream.boto3, "client")
    def test_landing_is_conditional_and_versioned(self, client):
        client.return_value.put_object.return_value = {"VersionId": "v1"}
        result = stream.handler(self.kinesis(), None)
        request = client.return_value.put_object.call_args.kwargs
        self.assertEqual(request["IfNoneMatch"], "*")
        self.assertTrue(request["Key"].startswith("incoming/sales/kinesis/"))
        self.assertEqual(result["version_id"], "v1")
        self.assertEqual(json.loads(request["Body"]), self.row)

    @patch.dict(os.environ, {"DATA_BUCKET": "warehouse"})
    @patch.object(stream.boto3, "client")
    def test_invalid_batch_never_partially_lands(self, client):
        event = self.kinesis()
        event["Records"].append({
            "eventSource": "aws:kinesis", "eventSourceARN": "arn:stream",
            "eventID": "shardId-000:2", "kinesis": {"sequenceNumber": "2", "data": "invalid"},
        })
        with self.assertRaises(ValueError):
            stream.handler(event, None)
        client.assert_not_called()  # The valid first record must not land before the bad second record.

    @patch.dict(os.environ, {"DATA_BUCKET": "warehouse", "STATE_MACHINE_ARN": "workflow"})
    @patch.object(stream.boto3, "client")
    def test_landed_key_enters_existing_dispatcher(self, client):
        client.return_value.put_object.return_value = {"VersionId": "v1"}
        landed = stream.handler(self.kafka(), None)
        dispatcher_spec = importlib.util.spec_from_file_location(
            "stream_test_dispatcher", ROOT / "lambda" / "dispatcher.py"
        )
        dispatcher = importlib.util.module_from_spec(dispatcher_spec)
        dispatcher_spec.loader.exec_module(dispatcher)
        client.return_value.start_execution.return_value = {"executionArn": "execution"}
        event = {"Records": [{"messageId": "s3-message", "body": json.dumps({"Records": [{
            "eventName": "ObjectCreated:Put",
            "s3": {"bucket": {"name": landed["bucket"]},
                   "object": {"key": landed["key"], "versionId": landed["version_id"]}},
        }]})}]}
        self.assertEqual(dispatcher.handler(event, None), {"batchItemFailures": []})
        load = json.loads(client.return_value.start_execution.call_args.kwargs["input"])
        self.assertEqual(load["key"], landed["key"])
        self.assertEqual(load["version_id"], "v1")

    @patch.dict(os.environ, {"DATA_BUCKET": "warehouse"})
    @patch.object(stream.boto3, "client")
    def test_duplicate_is_verified_not_overwritten(self, client):
        kind, digest, body, count = stream.decode_batch(self.kafka())
        # Conditional S3 retries return 412 rather than a new object version.
        client.return_value.put_object.side_effect = ClientError(
            {"Error": {"Code": "PreconditionFailed"}}, "PutObject"
        )
        client.return_value.head_object.return_value = {
            "VersionId": "v1", "Metadata": {"sha256": stream.hashlib.sha256(body).hexdigest()},
        }
        result = stream.handler(self.kafka(), None)
        self.assertEqual(result["version_id"], "v1")
        client.return_value.put_object.assert_called_once()

    @patch.dict(os.environ, {"DATA_BUCKET": "warehouse"})
    @patch.object(stream.boto3, "client")
    def test_conflicting_existing_object_fails(self, client):
        client.return_value.put_object.side_effect = ClientError(
            {"Error": {"Code": "PreconditionFailed"}}, "PutObject"
        )
        client.return_value.head_object.return_value = {"Metadata": {"sha256": "wrong"}}
        with self.assertRaisesRegex(ValueError, "conflicting"):
            stream.handler(self.kafka(), None)

    @patch.dict(os.environ, {"DATA_BUCKET": "warehouse"})
    @patch.object(stream.boto3, "client")
    def test_storage_error_is_retried_by_source(self, client):
        client.return_value.put_object.side_effect = ClientError(
            {"Error": {"Code": "AccessDenied"}}, "PutObject"
        )
        with self.assertRaises(ClientError):
            stream.handler(self.kinesis(), None)
        client.return_value.head_object.assert_not_called()

    @patch.dict(os.environ, {"DATA_BUCKET": "warehouse"})
    @patch.object(stream.boto3, "client")
    def test_missing_version_fails(self, client):
        client.return_value.put_object.return_value = {}
        with self.assertRaisesRegex(RuntimeError, "versioning"):
            stream.handler(self.kinesis(), None)
