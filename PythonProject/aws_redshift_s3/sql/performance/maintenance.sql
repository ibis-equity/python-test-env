-- Advisory only. Review table health, workload impact, locks, and free space
-- before running maintenance. Never execute these commands in the load batch.
-- ANALYZE refreshes planner statistics used to estimate row counts and choose
-- plans; predicate-column analysis focuses work on columns used in filters.
ANALYZE warehouse.fact_sales PREDICATE COLUMNS;
ANALYZE warehouse.dim_customer;
ANALYZE warehouse.dim_product;
ANALYZE warehouse.dim_date;

-- Redshift performs automatic vacuuming. Run targeted VACUUM only when
-- SVV_TABLE_INFO and workload evidence show that automatic maintenance is not
-- sufficient. VACUUM cannot run inside a transaction block.
-- VACUUM SORT ONLY warehouse.fact_sales TO 95 PERCENT;
