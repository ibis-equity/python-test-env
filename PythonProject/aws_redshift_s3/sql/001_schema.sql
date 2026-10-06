-- Bootstrap only. CREATE TABLE IF NOT EXISTS does not evolve existing tables.
CREATE SCHEMA IF NOT EXISTS staging;
CREATE SCHEMA IF NOT EXISTS warehouse;
CREATE SCHEMA IF NOT EXISTS etl;
CREATE SCHEMA IF NOT EXISTS reporting;

-- Explicit encodings use AZ64 for compact numeric/date storage and ZSTD for
-- text; RAW is reserved for frequently filtered/sorted fact columns.
-- Staging holds incoming order-line snapshots; the loader resolves repeated
-- business keys rather than assuming the input is already unique.
CREATE TABLE IF NOT EXISTS staging.sales (
    order_id            VARCHAR(64)   ENCODE ZSTD NOT NULL,
    line_id             INTEGER       ENCODE AZ64 NOT NULL,
    order_timestamp     TIMESTAMP     ENCODE AZ64 NOT NULL,
    customer_id         BIGINT        ENCODE AZ64 NOT NULL,
    customer_name       VARCHAR(200)  ENCODE ZSTD NOT NULL,
    customer_region     VARCHAR(100)  ENCODE ZSTD NOT NULL,
    product_id          BIGINT        ENCODE AZ64 NOT NULL,
    product_name        VARCHAR(200)  ENCODE ZSTD NOT NULL,
    category            VARCHAR(100)  ENCODE ZSTD NOT NULL,
    quantity            INTEGER       ENCODE AZ64 NOT NULL,
    unit_price          DECIMAL(18,2) ENCODE AZ64 NOT NULL,
    discount_amount     DECIMAL(18,2) ENCODE AZ64 NOT NULL,
    updated_at          TIMESTAMP     ENCODE AZ64 NOT NULL
)
DISTSTYLE AUTO;

-- These dimensions are Type 1: each natural key retains only its latest
-- attributes. ALL is suitable for a small customer lookup used across nodes.
CREATE TABLE IF NOT EXISTS warehouse.dim_customer (
    customer_id         BIGINT        ENCODE AZ64 NOT NULL,
    customer_name       VARCHAR(200)  ENCODE ZSTD NOT NULL,
    customer_region     VARCHAR(100)  ENCODE ZSTD NOT NULL,
    source_updated_at   TIMESTAMP     ENCODE AZ64 NOT NULL
)
DISTSTYLE ALL;

-- AUTO lets Redshift choose a distribution strategy as the product dimension
-- grows; its attributes are likewise maintained as current Type 1 values.
CREATE TABLE IF NOT EXISTS warehouse.dim_product (
    product_id          BIGINT        ENCODE AZ64 NOT NULL,
    product_name        VARCHAR(200)  ENCODE ZSTD NOT NULL,
    category            VARCHAR(100)  ENCODE ZSTD NOT NULL,
    source_updated_at   TIMESTAMP     ENCODE AZ64 NOT NULL
)
DISTSTYLE AUTO;

-- The date dimension is a compact lookup shared across nodes. Sorting by the
-- date value supports range lookups and keeps date-oriented scans efficient.
CREATE TABLE IF NOT EXISTS warehouse.dim_date (
    date_key            INTEGER       ENCODE AZ64 NOT NULL,
    date_value          DATE          ENCODE AZ64 NOT NULL,
    calendar_year       SMALLINT      ENCODE AZ64 NOT NULL,
    calendar_quarter    SMALLINT      ENCODE AZ64 NOT NULL,
    month_number        SMALLINT      ENCODE AZ64 NOT NULL,
    month_name          VARCHAR(9)    ENCODE ZSTD NOT NULL,
    day_of_month        SMALLINT      ENCODE AZ64 NOT NULL,
    day_of_week         SMALLINT      ENCODE AZ64 NOT NULL,
    day_name            VARCHAR(9)    ENCODE ZSTD NOT NULL,
    iso_week_number     SMALLINT      ENCODE AZ64 NOT NULL,
    is_weekend          BOOLEAN       ENCODE RAW NOT NULL
)
DISTSTYLE ALL
SORTKEY (date_value);

-- Grain: one current row per (order_id, line_id), not a full change history.
-- Customer distribution colocates common customer joins/aggregations; date then
-- customer sort order favors time-window reporting. RAW leaves the sort columns
-- uncompressed as an initial encoding choice; all encodings preserve their values.
CREATE TABLE IF NOT EXISTS warehouse.fact_sales (
    order_id            VARCHAR(64)   ENCODE ZSTD NOT NULL,
    line_id             INTEGER       ENCODE AZ64 NOT NULL,
    order_timestamp     TIMESTAMP     ENCODE AZ64 NOT NULL,
    order_date          DATE          ENCODE RAW NOT NULL,
    customer_id         BIGINT        ENCODE RAW NOT NULL,
    product_id          BIGINT        ENCODE AZ64 NOT NULL,
    quantity            INTEGER       ENCODE AZ64 NOT NULL,
    unit_price          DECIMAL(18,2) ENCODE AZ64 NOT NULL,
    discount_amount     DECIMAL(18,2) ENCODE AZ64 NOT NULL,
    gross_amount        DECIMAL(38,2) ENCODE AZ64 NOT NULL,
    net_amount           DECIMAL(38,2) ENCODE AZ64 NOT NULL,
    updated_at          TIMESTAMP     ENCODE AZ64 NOT NULL,
    loaded_at           TIMESTAMP     ENCODE AZ64 NOT NULL,
    batch_id            VARCHAR(64)   ENCODE ZSTD NOT NULL
)
DISTSTYLE KEY
DISTKEY (customer_id)
SORTKEY (order_date, customer_id);

-- One row per successfully processed batch is the replay/idempotency ledger;
-- its small size suits ALL distribution and batch_id lookups.
CREATE TABLE IF NOT EXISTS etl.load_history (
    batch_id            VARCHAR(64)   ENCODE ZSTD NOT NULL,
    source_uri          VARCHAR(2048) ENCODE ZSTD NOT NULL,
    loaded_count        BIGINT        ENCODE AZ64 NOT NULL,
    loaded_at           TIMESTAMP     ENCODE AZ64 NOT NULL
)
DISTSTYLE ALL
SORTKEY (batch_id);
