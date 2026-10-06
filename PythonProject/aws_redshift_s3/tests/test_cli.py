"""Offline CLI regressions: pagination, quality exit status, and asynchronous waits.

Mocks replace Data API calls; these tests do not establish live database or IAM
correctness. Stacked patch decorators inject arguments from the bottom upward.
"""

import os
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

from main import connection, main, print_results, wait_for_statement


class CliTests(unittest.TestCase):
    """Exercise operator behavior without opening network connections."""

    @patch("builtins.print")
    def test_result_rows_counted_across_pages(self, output):
        client = MagicMock()
        client.get_paginator.return_value.paginate.return_value = [
            {"ColumnMetadata": [], "Records": [[{"longValue": 1}]]},
            {"ColumnMetadata": [], "Records": [[{"longValue": 2}], [{"longValue": 3}]]},
        ]
        self.assertEqual(print_results(client, "statement"), 3)
        self.assertEqual(output.call_count, 2)

    @patch("main.print_results")
    @patch("main.wait_for_statement", return_value={"HasResultSet": True})
    @patch("main.connection", return_value={})
    @patch("main.boto3.client")
    def test_quality_command_fails_on_violations(self, client, config, wait, results):
        path = Path(__file__).resolve().parents[1] / "sql" / "quality" / "checks.sql"
        results.return_value = 1
        client.return_value.execute_statement.return_value = {"Id": "statement"}
        with patch("sys.argv", ["main.py", "query", str(path), "--fail-on-rows"]):
            with self.assertRaisesRegex(RuntimeError, "violation rows"):
                main()
        self.assertGreater(results.call_count, 1)  # Failure must not stop at the first violation query.

    @patch("main.print_results", return_value=0)
    @patch("main.wait_for_statement", return_value={"HasResultSet": True})
    @patch("main.connection", return_value={})
    @patch("main.boto3.client")
    def test_quality_command_succeeds_on_clean_checks(self, client, config, wait, results):
        path = Path(__file__).resolve().parents[1] / "sql" / "quality" / "checks.sql"
        client.return_value.execute_statement.return_value = {"Id": "statement"}
        with patch("sys.argv", ["main.py", "query", str(path), "--fail-on-rows"]):
            main()

    @patch("main.print_results", return_value=1)
    @patch("main.wait_for_statement", return_value={"HasResultSet": True})
    @patch("main.connection", return_value={})
    @patch("main.boto3.client")
    def test_query_without_quality_flag_accepts_rows(self, client, config, wait, results):
        path = Path(__file__).resolve().parents[1] / "sql" / "quality" / "checks.sql"
        client.return_value.execute_statement.return_value = {"Id": "statement"}
        with patch("sys.argv", ["main.py", "query", str(path)]):
            main()

    @patch("main.time.sleep")
    def test_wait_returns_terminal_success(self, sleep):
        client = MagicMock()
        client.describe_statement.side_effect = [
            {"Status": "SUBMITTED"}, {"Status": "STARTED"},
            {"Status": "FINISHED", "HasResultSet": True},
        ]
        result = wait_for_statement(client, "statement", 10)
        self.assertTrue(result["HasResultSet"])
        self.assertEqual(sleep.call_count, 2)

    def test_wait_surfaces_failure(self):
        client = MagicMock()
        client.describe_statement.return_value = {"Status": "FAILED", "Error": "bad SQL"}
        with self.assertRaisesRegex(RuntimeError, "bad SQL"):
            wait_for_statement(client, "statement", 10)

    @patch("main.time.monotonic", side_effect=[0, 11])
    def test_timeout_does_not_claim_cancellation(self, clock):
        client = MagicMock()
        with self.assertRaisesRegex(TimeoutError, "still running"):
            wait_for_statement(client, "statement", 10)
        client.cancel_statement.assert_not_called()  # A polling deadline is not server-side cancellation.

    @patch.dict(os.environ, {}, clear=True)  # Host AWS configuration must not mask missing settings.
    def test_missing_configuration_is_explicit(self):
        with self.assertRaisesRegex(ValueError, "REDSHIFT_CLUSTER_ID"):
            connection()

    @patch.dict(os.environ, {
        "REDSHIFT_CLUSTER_ID": "cluster", "REDSHIFT_DATABASE": "database",
        "REDSHIFT_SECRET_ARN": "secret",
    }, clear=True)
    def test_connection_maps_data_api_arguments(self):
        self.assertEqual(connection(), {
            "ClusterIdentifier": "cluster", "Database": "database", "SecretArn": "secret",
        })
