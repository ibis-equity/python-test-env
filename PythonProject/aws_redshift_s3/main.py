"""Run warehouse bootstrap, queries, inspection, and explicit source replays.

AWS calls use the normal credential provider chain. Bootstrap submits individual
statements, so earlier successful DDL survives a later failure; ingestion instead
uses a single batch transaction in the worker Lambda.
"""

import argparse
import hashlib
import json
import os
import time
import uuid
from pathlib import Path

import boto3

from warehouse.sample import generate_sales
from warehouse.sql import split_statements


def wait_for_statement(client, statement_id, timeout):
    """Poll terminal Data API status; a local timeout does not cancel remote SQL."""
    deadline = time.monotonic() + timeout  # Wall-clock corrections must not extend the wait.
    while time.monotonic() < deadline:
        result = client.describe_statement(Id=statement_id)
        if result["Status"] == "FINISHED":
            return result
        if result["Status"] in {"FAILED", "ABORTED"}:
            raise RuntimeError(f"{statement_id}: {result.get('Error', result['Status'])}")
        time.sleep(2)
    raise TimeoutError(
        f"Statement {statement_id} is still running; inspect it with the status command."
    )


def connection():
    """Translate required environment settings into Data API connection arguments."""
    names = ("REDSHIFT_CLUSTER_ID", "REDSHIFT_DATABASE", "REDSHIFT_SECRET_ARN")
    missing = [name for name in names if not os.environ.get(name)]
    if missing:
        raise ValueError(f"Missing environment variables: {', '.join(missing)}")
    return dict(zip(
        ("ClusterIdentifier", "Database", "SecretArn"),
        (os.environ[name] for name in names),
    ))


def print_results(client, statement_id):
    """Print typed Data API pages and count every row for optional quality gating."""
    row_count = 0
    for page in client.get_paginator("get_statement_result").paginate(Id=statement_id):
        row_count += len(page["Records"])
        print(json.dumps({
            "columns": page["ColumnMetadata"], "rows": page["Records"],
        }, default=str))
    return row_count


def main():
    """Dispatch local or AWS operations, allowing failures to exit unsuccessfully."""
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    sample = commands.add_parser("sample", help="Generate USD retail JSON Lines")
    sample.add_argument("--rows", type=int, default=1000)
    sample.add_argument("--output", type=Path, default=Path("sales.jsonl"))
    bootstrap = commands.add_parser("bootstrap", help="Apply ordered warehouse SQL")
    bootstrap.add_argument("--timeout", type=int, default=900)
    query = commands.add_parser("query", help="Execute a SQL file; print Data API results")
    query.add_argument("file", type=Path)
    query.add_argument("--timeout", type=int, default=900)
    query.add_argument(
        "--fail-on-rows", action="store_true",
        help="Exit unsuccessfully if any query returns rows (for violation-only quality SQL)",
    )
    status = commands.add_parser("status")
    status.add_argument("statement_id")
    replay = commands.add_parser("replay", help="Start a new attempt for an exact failed source version")
    replay.add_argument("--bucket", required=True)
    replay.add_argument("--key", required=True)
    replay.add_argument("--version-id", required=True)
    replay.add_argument("--state-machine-arn", required=True)
    args = parser.parse_args()
    if args.command == "sample":
        # Sample generation stays usable without AWS credentials or API clients.
        generate_sales(args.output, args.rows)
        print(f"Created {args.rows} rows in {args.output}")
        return
    if args.command == "replay":
        batch_id = hashlib.sha256(
            f"{args.bucket}\n{args.key}\n{args.version_id}".encode()
        ).hexdigest()
        attempt = uuid.uuid4().hex  # New API attempt; the warehouse ledger retains batch_id.
        response = boto3.client("stepfunctions").start_execution(
            stateMachineArn=args.state_machine_arn,
            name=f"{batch_id[:48]}-{attempt[:16]}",  # Stay within the execution name limit.
            input=json.dumps({
                "bucket": args.bucket, "key": args.key, "version_id": args.version_id,
                "batch_id": batch_id, "attempt_token": attempt,
            }),
        )
        print(response["executionArn"])
        return
    client = boto3.client("redshift-data")
    if args.command == "status":
        print(json.dumps(client.describe_statement(Id=args.statement_id), default=str, indent=2))
        return
    config = connection()
    # Resolve bootstrap files beside this module, not relative to the invoking shell.
    paths = (
        sorted((Path(__file__).parent / "sql").glob("[0-9][0-9][0-9]_*.sql"))
        if args.command == "bootstrap" else [args.file]
    )
    returned_rows = 0
    for path in paths:
        for sql in split_statements(path.read_text(encoding="utf-8")):
            response = client.execute_statement(**config, Sql=sql)
            statement_id = response["Id"]
            print(f"{path.name}: {statement_id}", flush=True)
            result = wait_for_statement(client, statement_id, args.timeout)
            if args.command == "query" and result.get("HasResultSet"):
                returned_rows += print_results(client, statement_id)
    # Evaluate all violation queries before failing, preserving complete diagnostic output.
    if args.command == "query" and args.fail_on_rows and returned_rows:
        raise RuntimeError(f"Quality checks returned {returned_rows} violation rows")


if __name__ == "__main__":
    main()
