# Retail sales data models

## Scope and lifecycle

This warehouse stores the current accepted snapshot of each retail order line.
The business grain is exactly one row per `(order_id, line_id)` in
`warehouse.fact_sales`. A new source snapshot replaces that line only when its
`updated_at` is newer; an older snapshot is ignored. Identical duplicate snapshots
are harmless. Conflicting snapshots with the same key and `updated_at` are
ambiguous and reject the complete load.

Customer and product descriptive attributes use Type 1 semantics: each dimension
keeps the latest observed `source_updated_at` version. They do not preserve
historical attribute values. Equal-time conflicting values are rejected, including
conflicts against the currently stored dimension row. Fact corrections are
transactional with their dimension updates and source-batch audit entry.

The sample and SQL assume UTC timestamps without offsets and USD amounts. They
do not convert currencies. Returns, refunds, negative-quantity adjustments,
deletions/tombstones, tax, shipping, multi-currency, and Type 2 history are out
of scope. A refund/return model needs explicit signed measures and business keys;
do not encode refunds as negative sales in this contract. `net_amount` is
`quantity * unit_price - discount_amount`, with one line-level discount amount.

## Conceptual model

```text
Customer 1 --- * Sales line * --- 1 Product
                         |
                         * --- 1 Calendar date
```

An order can contain many lines, but order header attributes are not modeled.
Sales lines reference the current Type 1 customer and product descriptions.
`etl.load_history` separately records successfully applied source batches; it is
an operational ledger, not a business dimension.

## Logical model

| Entity | Grain / key | Attributes and rules |
|---|---|---|
| `staging.sales` | One raw JSON Lines record; candidate key `(order_id, line_id)` | Exact COPY contract columns: `order_id VARCHAR(64)`, `line_id INTEGER`, `order_timestamp TIMESTAMP`, `customer_id BIGINT`, `customer_name VARCHAR(200)`, `customer_region VARCHAR(100)`, `product_id BIGINT`, `product_name VARCHAR(200)`, `category VARCHAR(100)`, `quantity INTEGER`, `unit_price DECIMAL(18,2)`, `discount_amount DECIMAL(18,2)`, `updated_at TIMESTAMP`. All columns are NOT NULL. |
| `warehouse.dim_customer` | One current row per `customer_id` | Type 1 `customer_name`, `customer_region`, and source `updated_at`. |
| `warehouse.dim_product` | One current row per `product_id` | Type 1 `product_name`, `category`, and source `updated_at`. |
| `warehouse.dim_date` | One calendar row per observed `date_value` | Date key and calendar attributes. The loader inserts all distinct dates observed in incoming stage data; it does not prebuild unobserved dates. |
| `warehouse.fact_sales` | One current row per `(order_id, line_id)` | Event time/date, customer/product IDs, quantity, unit price, discount, gross and net amounts, source update time, load time, and batch ID. |
| `etl.load_history` | One successfully committed row per 64-character batch ID | Original source S3 URI, count of inserted or updated fact lines, and load timestamp. |

The identifiers are treated as positive numeric IDs for customers/products and
positive line numbers; order IDs and descriptive text must not be blank. Quantity,
unit price, and discount cannot be negative; discount cannot exceed extended
price; and `updated_at` must be at or after `order_timestamp`. Zero quantity and
zero monetary values are accepted. Database PK/FK declarations are intentionally
omitted: Redshift treats such constraints as informational, and the loader does
not rely on them for uniqueness or referential integrity.

## Physical model

The bootstrap creates separate `staging`, `warehouse`, `etl`, and `reporting`
schemas. `staging.sales` uses the exact 13-column input contract and NOT NULL
columns. It is a permanent bootstrap template; each load creates a session-local
`stage_sales` with `LIKE staging.sales`, COPYs into it, then calls the procedure
in the same `BatchExecuteStatement` transaction/session. The procedure does not
drop or truncate the caller's stage table.

`warehouse.fact_sales` is `DISTSTYLE KEY DISTKEY(customer_id)` and has compound
`SORTKEY(order_date, customer_id)`. This is an initial design for frequent
customer joins and date-range reporting, not a universal optimum. It can skew
when customer IDs are highly imbalanced; inspect per-slice workload and
`SVV_TABLE_INFO` before changing it. `dim_customer` is `DISTSTYLE ALL` to avoid
redistribution for a presumed-small customer dimension. `dim_product` uses
`DISTSTYLE AUTO` because product cardinality and growth are less certain; allow
automatic optimization or benchmark an explicit alternative before changing it.
`dim_date` is `DISTSTYLE ALL` as a small calendar lookup.

The schema uses explicit `AZ64` for numeric/date/time columns, `ZSTD` for
variable-length text, and `RAW` for the fact sort-key columns. This is a
reviewable initial strategy rather than a universal encoding prescription.
`ANALYZE COMPRESSION` in `sql\performance\compression.sql` is advisory and does
not change a table. Measure storage, COPY/update cost, and query performance
before a physical redesign.

No physical PK/FK constraints are declared. Facts, dimensions, and the audit
ledger rely on loader checks and the exclusive ledger-table lock, not optimizer
assumptions about constraints.

## Load contract and atomicity

For each batch, the worker submits exactly these statements, in order, through
one Redshift Data API `BatchExecuteStatement` call:

```sql
SET query_group TO 'etl';
CREATE TEMP TABLE stage_sales (LIKE staging.sales);
COPY stage_sales
  FROM 's3://<bucket>/manifests/<batchid>.json'
  IAM_ROLE '<copy role>'
  MANIFEST FORMAT AS JSON 'auto'
  DATEFORMAT 'auto'
  TIMEFORMAT 'auto';
CALL etl.load_sales('<64 lowercase hex batchid>', '<s3 source object URI>');
```

For gzip input the worker adds `GZIP` to COPY and retains the `.gz` snapshot
extension; it otherwise uses the same JSON Lines contract and transaction.

The manifest refers to the immutable worker-created snapshot; the procedure's
`source_uri` argument is the original input object URI. `batch_id` is derived
from the source bucket, key, and exact S3 version by the ingestion code. All
four statements execute in one transaction and session: the temp table is shared
with COPY and the procedure, and a procedure error rolls back COPY and all
warehouse changes. The temp stage remains session-scoped; the loader performs no
explicit COMMIT, TRUNCATE, or stage DROP.

`etl.load_sales` validates the lowercase 64-character batch ID, source URI,
nonempty stage, required content, numeric/date rules, same-batch timestamp
conflicts, and equal-time conflicts with stored facts/dimensions before mutation.
It locks `etl.load_history` first, then checks for a replay. A matching successful
batch returns without applying it twice; reusing the same batch ID for a different
source URI raises an error. The exclusive lock serializes all writers that use
this procedure, so history check, Type 1 dimensions, calendar dates, fact inserts
or newer-only updates, and the history row commit as one unit. Other writers must
follow the same locking protocol.

The history `loaded_count` is the number of deduplicated fact lines actually
inserted or updated. Stale rows and identical replays do not count. The history
row is inserted last and only on success. It is an idempotency ledger, not a full
COPY attempt/error log.

## Reporting

`reporting.sales_detail` joins line facts to the current customer/product
descriptions and calendar attributes. Because customer/product are Type 1, this
view shows current labels for historical sales. `reporting.daily_sales` is a
regular view and is immediately consistent after a successful load.
`reporting.monthly_sales_trend` provides month-over-month net revenue change;
its prior-month revenue is NULL unless the preceding observed month is exactly
one calendar month earlier. The change ratio is NULL for the first observed
month, after a gap in observed months, and when the prior month's revenue is
zero. The view does not generate zero-sales calendar months.
`reporting.customer_cohort_retention` is an optional monthly first-purchase
cohort view based on current customer IDs and observed activity.

There is no materialized daily aggregate in this bootstrap, so no asynchronous
refresh can lag the facts or interfere with the load transaction. If a materialized
aggregate is introduced later, schedule and monitor refresh outside
`etl.load_sales`; do not claim it is current unless refresh completion is tracked.

## Access and ownership

The deployment's initial managed-admin Data API identity can bootstrap and load.
For a dedicated runtime identity, configure AWS Data API/IAM authorization and
the database role separately. `sql\access\roles.sql` grants the loader the staging
template, procedure, and required DML; the reader receives SELECT only on
reporting views, not base facts, dimensions, the ledger, or staging rows.

The writer must be able to create the session temp table and access the procedure
and schemas. More importantly, Redshift requires the table owner or a superuser
to acquire the exclusive lock on `etl.load_history`; ordinary SELECT/INSERT
grants do not provide ownership. Assign ownership of that table to the dedicated
loader database user as a reviewed deployment step, or retain a controlled
superuser runtime. Verify procedure execution and table-lock behavior in the
target Redshift version before removing the admin identity. Do not grant the
reader role loader privileges or access to the admin secret.

## Files

| File | Purpose |
|---|---|
| `sql\001_schema.sql` | Bootstrap schemas and physical tables. |
| `sql\002_load_sales.sql` | Transactional, serialized, replay-safe load procedure. |
| `sql\003_reporting.sql` | Current-state reporting views and cohort analysis. |
| `sql\quality\checks.sql` | Read-only data integrity diagnostics; clean checks return no rows. |
| `sql\access\roles.sql` | Deliberately manual database roles and least-privilege grants. |
| `sql\performance\diagnostics.sql` | Provisioned Redshift query, skew, WLM, table, and EXPLAIN diagnostics. |
| `sql\performance\maintenance.sql` | Separate ANALYZE guidance and commented targeted VACUUM example. |
| `sql\performance\compression.sql` | Non-mutating compression recommendations and encoding guidance. |
