# Redshift performance engineering

Performance decisions are workload-specific. The supplied SQL and WLM settings
are a reproducible baseline, not premeasured guarantees.

## Query tuning workflow

Capture query text/ID, parameters, row counts, concurrency, cluster size,
queue time, execution time, spill, and bytes scanned. Use
`sql\performance` diagnostics and `SYS_QUERY_HISTORY` to distinguish queuing
from execution problems. Diagnostic results depend on user privileges.

Run controlled benchmarks with the result cache disabled:

```sql
SET enable_result_cache_for_session TO OFF;
SET query_group TO 'reporting';
EXPLAIN
SELECT customer_id, SUM(net_amount)
FROM warehouse.fact_sales
WHERE order_date >= DATE '2025-01-01'
  AND order_date < DATE '2025-02-01'
GROUP BY customer_id;
```

Compare repeated runs with identical predicates, data, statistics, and concurrency.
Record p50/p95 and ingestion throughput, not only the fastest warm-cache result.
Inspect `SYS_QUERY_DETAIL` and provisioned cluster views for redistribution,
disk-based steps, skew, and poor estimates. `DS_DIST_NONE`/`DS_DIST_ALL_NONE`
usually indicate colocated joins; `DS_DIST_BOTH` and large broadcasts warrant
investigation, but a tiny dimension broadcast is not inherently wrong.

Use projected columns instead of `SELECT *`, range predicates directly on sort
columns instead of applying functions/casts to every row, and compatible join-key
types. Aggregate/filter before expensive joins when semantics permit. Avoid
unnecessary DISTINCT, correlated repeated scans, wide intermediate rows, and
accidental many-to-many joins. Confirm business totals after every rewrite.
Use reporting aggregates only when their freshness/grain match the question.

## Distribution and sorting

The physical model colocates customer joins via `customer_id` and uses small
replicated dimensions or AUTO distribution as documented in `data-models.md`.
Replication saves redistribution only while dimensions remain small; a very large
ALL dimension increases storage and load work on every node. Evaluate AUTO/KEY
when cardinality or workload changes.

Inspect `SVV_TABLE_INFO` skew, unsorted percentage, stats_off, table size, and the
actual query plans. Hot/unknown customer IDs can create slice skew even with many
distinct customers. Do not choose DISTKEY solely by high cardinality; weigh
large frequent joins and filtered-row distribution. Never change a production
key based on a single EXPLAIN.

Leading `order_date` supports date-pruned reporting. Compound sort keys favor
predicates on the prefix; evaluate alternate keys or automatic table optimization
if access patterns differ. Match ETL ordering to sort keys where affordable.
Rebuild candidate tables in an isolated schema, copy representative data, compare
queries and loads, and perform a controlled cutover only after checking counts,
ownership, grants, dependencies, and storage headroom.

## Workload Management

Terraform sets provisioned cluster Auto WLM queues classified by query groups:
`etl` for loads and `reporting` for BI, with priorities and query-monitoring rules.
Auto WLM manages memory/concurrency; do not add manual queue memory percentages
to an automatic configuration. Review the exact generated `wlm_json_configuration`.
Query groups are session settings, not security boundaries; BI identities can
otherwise relabel themselves. Use database roles and access isolation too.

Observe queue wait, running queries, spills, and QMR actions before changing
priorities or limits. The execution-time abort threshold bounds expensive work
but can terminate legitimate ELT queries: choose thresholds from your SLOs.
QMR abort does not stop COPY or maintenance commands such as VACUUM/ANALYZE;
use explicit operational timeouts and cancellation procedures for those.
Administrative work must remain reachable via the provisioned superuser queue.
Short-query acceleration benefits appropriate short queries, not long ELT.

Concurrency scaling and elastic resize are capacity options, not replacements for
bad plans. Enable scaling deliberately with usage limits, budgets, and alerting.
Some write/query patterns are ineligible; measure rather than assume they scale.
Parameter changes may require a cluster reboot or new sessions; inspect pending
apply status during deployment.

## VACUUM and ANALYZE

Redshift performs automatic maintenance. Monitor it before adding more work.
Updates/deletes create obsolete rows; explicit VACUUM can reclaim/sort when
automatic activity cannot keep up. Use the maintenance SQL separately from the
transactional load: VACUUM cannot run inside the batch transaction.

Run ANALYZE after substantial loads/schema changes if statistics remain stale.
`ANALYZE ... PREDICATE COLUMNS` is useful for established filter/join columns;
a newly created table needs full statistics. Schedule maintenance during low load,
bound its duration, and monitor disk headroom. Avoid unconditional daily FULL
vacuum across every table or using TRUNCATE as an unreviewed performance shortcut.

## Compression

AZ64 is suited to many numeric/date/timestamp columns, ZSTD to variable-length
strings, and RAW can be appropriate for leading sort-key columns. The physical
schema documents its explicit encoding choices. AUTO encoding offers workload-
driven management but should not be confused with explicit per-column encodings.

Use `ANALYZE COMPRESSION` on representative data to compare recommendations and
measure scan time, CPU, storage, and load cost. It reports recommendations; it does
not rewrite tables. Encoding changes can lock/rewrite data and need storage
headroom. Evaluate a candidate table before making large online changes, preserve
grants/dependencies, and confirm compressed size and plan behavior after cutover.

## Acceptance gates

Agree workload size and skew, dashboard p95 latency, hourly ingestion throughput,
maximum acceptable queue delay, freshness, cost envelope, and recovery time before
claiming enterprise scale. Run concurrent BI + ELT + maintenance workloads;
exercise duplicate delivery, out-of-order corrections, failed COPY, failed
quality validation, replay after commit, and restore. Keep the measurements with
your release evidence rather than claiming local mocks prove AWS performance.
