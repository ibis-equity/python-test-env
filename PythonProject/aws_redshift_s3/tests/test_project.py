"""Offline contract regressions for SQL parsing, sample data, and Lambda ingestion.

The tests inspect submitted API payloads rather than executing Redshift SQL.
Synthetic identifiers and mocked clients prevent account/credential dependencies.
"""

import importlib.util
import json
import os
import re
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

from botocore.exceptions import ClientError

from warehouse.sample import generate_sales
from warehouse.sql import split_statements

ROOT = Path(__file__).resolve().parents[1]


def module(name):
    """Load handler files by path because 'lambda' is a Python keyword, not an import name."""
    spec = importlib.util.spec_from_file_location(name, ROOT / "lambda" / f"{name}.py")
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


dispatcher = module("dispatcher")
worker = module("worker")
ENV = {
    "DATA_BUCKET": "warehouse-test", "STATE_MACHINE_ARN": "state-machine",
    "COPY_ROLE_ARN": "arn:aws:iam::123456789012:role/copy",
    "REDSHIFT_CLUSTER_ID": "cluster", "REDSHIFT_DATABASE": "analytics",
    "REDSHIFT_SECRET_ARN": "secret",
}


class SqlTests(unittest.TestCase):
    """Guard the staging contract and lexical splitting of procedure bodies."""

    def test_bootstrap_files_and_exact_copy_columns(self):
        schema = (ROOT / "sql" / "001_schema.sql").read_text()
        staging = schema.split("CREATE TABLE IF NOT EXISTS staging.sales (", 1)[1].split(
            "CREATE TABLE IF NOT EXISTS warehouse.dim_customer", 1
        )[0]
        # Restrict matching to column declarations so SQL comments do not alter the contract.
        columns = re.findall(r"^\s+([a-z_]+)\s+(?:VARCHAR|INTEGER|TIMESTAMP|BIGINT|DECIMAL)\b",
                             staging, re.M)
        self.assertEqual(columns, [
            "order_id", "line_id", "order_timestamp", "customer_id", "customer_name",
            "customer_region", "product_id", "product_name", "category", "quantity",
            "unit_price", "discount_amount", "updated_at",
        ])
        paths = sorted((ROOT / "sql").glob("[0-9][0-9][0-9]_*.sql"))
        self.assertEqual(len(paths), 3)
        statements = [split_statements(path.read_text()) for path in paths]
        self.assertEqual(len(statements[1]), 1)
        self.assertIn("CREATE OR REPLACE PROCEDURE etl.load_sales", statements[1][0])

    def test_procedure_and_comments(self):
        sql = """-- comment;
CREATE TABLE t (name varchar(10));
CREATE PROCEDURE p() AS $body$ BEGIN RAISE INFO 'it''s;ok'; END; $body$ LANGUAGE plpgsql;
SELECT "semi;colon", ';'; /* trailing ; */"""
        statements = split_statements(sql)
        self.assertEqual(len(statements), 3)
        self.assertIn("END;", statements[1])

    def test_invalid_quote(self):
        for sql in ("SELECT 'oops", "/* unfinished", "AS $$unfinished"):
            with self.assertRaises(ValueError):
                split_statements(sql)

    def test_sample(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "sales.jsonl"
            generate_sales(path, 25)
            rows = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertEqual(len(rows), 25)
        self.assertEqual(len({(r["order_id"], r["line_id"]) for r in rows}), 25)
        self.assertTrue(all(r["updated_at"] >= r["order_timestamp"] for r in rows))


@patch.dict(os.environ, ENV)
class PipelineTests(unittest.TestCase):
    """Exercise acknowledgement boundaries and snapshot/transaction request construction."""

    def load(self):
        """Build input using the production identity algorithm, including a fixed S3 version."""
        load = {"bucket": ENV["DATA_BUCKET"], "key": "incoming/sales/test.jsonl", "version_id": "v1"}
        load["batch_id"] = dispatcher.load_identity(load["bucket"], load["key"], load["version_id"])
        return load

    def event(self):
        """Model the nested S3 notification JSON carried as one SQS message body."""
        load = self.load()
        return {"Records": [{"messageId": "message-1", "body": json.dumps({"Records": [{
            "eventName": "ObjectCreated:Put",
            "s3": {"bucket": {"name": load["bucket"]},
                   "object": {"key": load["key"], "versionId": load["version_id"]}},
        }]})}]}

    @patch.object(dispatcher.boto3, "client")
    def test_dispatch(self, client):
        client.return_value.start_execution.return_value = {"executionArn": "execution"}
        self.assertEqual(dispatcher.handler(self.event(), None), {"batchItemFailures": []})
        request = client.return_value.start_execution.call_args.kwargs
        self.assertEqual(json.loads(request["input"]), self.load())
        self.assertEqual(request["name"], self.load()["batch_id"])

    @patch.object(dispatcher.boto3, "client")
    def test_duplicate_dispatch(self, client):
        client.return_value.start_execution.side_effect = ClientError(
            {"Error": {"Code": "ExecutionAlreadyExists", "Message": "exists"}}, "StartExecution"
        )
        self.assertEqual(dispatcher.handler(self.event(), None)["batchItemFailures"], [])

    @patch.object(dispatcher.boto3, "client")
    def test_retry_failed_dispatch(self, client):
        client.return_value.start_execution.side_effect = ClientError(
            {"Error": {"Code": "ThrottlingException", "Message": "slow"}}, "StartExecution"
        )
        self.assertEqual(dispatcher.handler(self.event(), None)["batchItemFailures"],
                         [{"itemIdentifier": "message-1"}])

    @patch.object(dispatcher.boto3, "client")
    def test_poison_message_does_not_retry_good_message(self, client):
        client.return_value.start_execution.return_value = {"executionArn": "execution"}
        event = self.event()
        event["Records"].extend([
            {"messageId": "bad-json", "body": "not json"},
            {"messageId": "bad-shape", "body": "[]"},
        ])
        with self.assertLogs(dispatcher.LOGGER, level="ERROR"):  # Expected failures must be observable.
            result = dispatcher.handler(event, None)
        self.assertEqual(result["batchItemFailures"],
                         [{"itemIdentifier": "bad-json"}, {"itemIdentifier": "bad-shape"}])

    @patch.object(dispatcher.boto3, "client")
    def test_encoded_key_is_decoded(self, client):
        client.return_value.start_execution.return_value = {"executionArn": "execution"}
        event = self.event()
        body = json.loads(event["Records"][0]["body"])
        body["Records"][0]["s3"]["object"]["key"] = "incoming%2Fsales%2Ffile+one.jsonl"
        event["Records"][0]["body"] = json.dumps(body)
        dispatcher.handler(event, None)
        load = json.loads(client.return_value.start_execution.call_args.kwargs["input"])
        self.assertEqual(load["key"], "incoming/sales/file one.jsonl")

    @patch.object(dispatcher.boto3, "client")
    def test_missing_version_rejected(self, client):
        event = self.event()
        body = json.loads(event["Records"][0]["body"])
        body["Records"][0]["s3"]["object"].pop("versionId")
        event["Records"][0]["body"] = json.dumps(body)
        with self.assertLogs(dispatcher.LOGGER, level="ERROR"):
            result = dispatcher.handler(event, None)
        self.assertEqual(result["batchItemFailures"], [{"itemIdentifier": "message-1"}])
        client.return_value.start_execution.assert_not_called()

    @patch.object(dispatcher.boto3, "client")
    def test_malformed_record_shapes_are_partial_failures(self, client):
        for record in (
            {"eventName": 3},
            {"eventName": "ObjectCreated:Put", "s3": []},
            {"eventName": "ObjectCreated:Put", "s3": {"bucket": {}, "object": []}},
        ):
            event = {"Records": [{"messageId": "bad", "body": json.dumps({"Records": [record]})}]}
            with self.assertLogs(dispatcher.LOGGER, level="ERROR"):
                result = dispatcher.handler(event, None)
            self.assertEqual(result["batchItemFailures"], [{"itemIdentifier": "bad"}])
        client.return_value.start_execution.assert_not_called()

    @patch.object(worker.boto3, "client")
    def test_submit_versioned_transaction(self, client):
        s3, redshift = MagicMock(), MagicMock()
        # Route both service clients separately while retaining one patched boto3 factory.
        client.side_effect = lambda service: {"s3": s3, "redshift-data": redshift}[service]
        s3.head_object.return_value = {"ContentLength": 100}
        redshift.batch_execute_statement.return_value = {"Id": "statement"}
        load = self.load()
        result = worker.handler({"action": "submit", "load": load}, None)
        self.assertEqual(result["statement_id"], "statement")
        self.assertEqual(s3.copy_object.call_args.kwargs["CopySource"]["VersionId"], "v1")
        request = redshift.batch_execute_statement.call_args.kwargs
        self.assertEqual(request["ClientToken"], load["batch_id"])
        self.assertEqual(len(request["Sqls"]), 4)
        self.assertIn("MANIFEST FORMAT AS JSON", request["Sqls"][2])
        self.assertIn("CALL etl.load_sales", request["Sqls"][3])
        manifest = json.loads(s3.put_object.call_args.kwargs["Body"])
        self.assertTrue(manifest["entries"][0]["mandatory"])

    @patch.object(worker.boto3, "client")
    def test_invalid_identity_no_aws_calls(self, client):
        load = self.load()
        load["batch_id"] = "bad"
        with self.assertRaises(ValueError):
            worker.submit(load)
        client.assert_not_called()

    @patch.object(worker.boto3, "client")
    def test_replay_uses_new_api_token_same_batch(self, client):
        s3, redshift = MagicMock(), MagicMock()
        client.side_effect = lambda service: {"s3": s3, "redshift-data": redshift}[service]
        s3.head_object.return_value = {"ContentLength": 100}
        redshift.batch_execute_statement.return_value = {"Id": "statement"}
        load = self.load()
        load["attempt_token"] = "a" * 32
        worker.submit(load)
        request = redshift.batch_execute_statement.call_args.kwargs
        self.assertNotEqual(request["ClientToken"], load["batch_id"])
        self.assertIn(load["batch_id"], request["Sqls"][-1])  # Ledger deduplication survives operator replay.

    @patch.object(worker.boto3, "client")
    def test_gzip_copy_option(self, client):
        s3, redshift = MagicMock(), MagicMock()
        client.side_effect = lambda service: {"s3": s3, "redshift-data": redshift}[service]
        s3.head_object.return_value = {"ContentLength": 100}
        redshift.batch_execute_statement.return_value = {"Id": "statement"}
        load = self.load()
        load["key"] += ".gz"
        load["batch_id"] = dispatcher.load_identity(load["bucket"], load["key"], load["version_id"])
        worker.submit(load)
        self.assertTrue(redshift.batch_execute_statement.call_args.kwargs["Sqls"][2].endswith(" GZIP"))
        self.assertTrue(s3.copy_object.call_args.kwargs["Key"].endswith(".gz"))

    @patch.object(worker.boto3, "client")
    def test_empty_or_oversized_source(self, client):
        for size in (0, worker.MAX_COPY_BYTES + 1):
            client.return_value.head_object.return_value = {"ContentLength": size}
            with self.assertRaises(ValueError):
                worker.submit(self.load())
        client.return_value.copy_object.assert_not_called()

    @patch.object(worker.boto3, "client")
    def test_failed_status_surfaces_error(self, client):
        client.return_value.describe_statement.return_value = {
            "Id": "s1", "Status": "FAILED", "Error": "COPY failed",
        }
        self.assertEqual(worker.handler({"action": "status", "statement_id": "s1"}, None),
                         {"statement_id": "s1", "status": "FAILED", "error": "COPY failed"})


if __name__ == "__main__":
    unittest.main()
