-- Advisory recommendations only; ANALYZE COMPRESSION does not alter tables.
-- Run on representative data and compare size, load cost, and query behavior
-- before considering an encoding change.
-- These recommendations depend on sampled values and should not be treated as
-- an automatic migration or as a substitute for workload-based evaluation.
ANALYZE COMPRESSION staging.sales;
ANALYZE COMPRESSION warehouse.dim_customer;
ANALYZE COMPRESSION warehouse.dim_product;
ANALYZE COMPRESSION warehouse.fact_sales;

-- Example design intent for an explicit-encoding candidate:
--   order_date DATE ENCODE RAW                    -- sort-key column
--   customer_id BIGINT ENCODE RAW                -- sort-key column
--   quantity INTEGER ENCODE AZ64                 -- compact numeric value
--   customer_name VARCHAR(200) ENCODE ZSTD       -- variable-length text
-- A separately evaluated candidate may use ENCODE AUTO for adaptive
-- management. The shipped model uses explicit encodings, with RAW sort keys.
