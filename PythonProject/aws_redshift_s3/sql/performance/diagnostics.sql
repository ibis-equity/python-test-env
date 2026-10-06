-- System views expose only history visible to the caller; recent completed
-- query metrics help locate slow work before changing the physical design.
-- Recent provisioned-cluster query history; visibility depends on the caller.
SELECT query_id,
       query_label,
       status,
       start_time,
       end_time,
       queue_time,
       execution_time,
       elapsed_time,
       returned_rows,
       returned_bytes,
       error_message,
       query_text
  FROM sys_query_history
 WHERE start_time >= DATEADD(day, -7, GETDATE())
 ORDER BY start_time DESC
 LIMIT 100;

-- Table size, skew, sort order, and statistics health.
SELECT "schema",
       "table",
       diststyle,
       sortkey1,
       sortkey_num,
       size AS size_mb,
       unsorted,
       stats_off,
       skew_rows,
       skew_sortkey1,
       vacuum_sort_benefit
  FROM svv_table_info
 WHERE "schema" IN ('staging', 'warehouse', 'etl')
 ORDER BY size DESC;

-- Active / queued work in provisioned WLM queues.
SELECT query,
       service_class,
       state,
       queue_time,
       exec_time,
       query_priority
  FROM stv_wlm_query_state
 ORDER BY queue_time DESC;

-- Per-slice row counts for a selected query help expose execution skew.
-- Replace the placeholder query_id (0) with one from SYS_QUERY_HISTORY.
SELECT query,
       segment,
       step,
       MIN(rows) AS min_rows_per_slice,
       MAX(rows) AS max_rows_per_slice,
       AVG(rows)::DECIMAL(38,2) AS avg_rows_per_slice,
       MAX(bytes) AS max_bytes_per_slice,
       SUM(CASE WHEN is_diskbased = 't' THEN 1 ELSE 0 END) > 0 AS used_disk
  FROM svl_query_report
 WHERE query = 0
 GROUP BY query, segment, step
 ORDER BY segment, step;

-- Representative plan: compare EXPLAIN before and after any model change.
EXPLAIN
SELECT f.customer_id,
       SUM(f.net_amount) AS net_revenue
  FROM warehouse.fact_sales f
 WHERE f.order_date >= DATE '2025-01-01'
   AND f.order_date < DATE '2025-02-01'
 GROUP BY f.customer_id;

EXPLAIN
SELECT f.order_date,
       c.customer_region,
       SUM(f.net_amount) AS net_revenue
  FROM warehouse.fact_sales f
  JOIN warehouse.dim_customer c ON c.customer_id = f.customer_id
 WHERE f.order_date >= DATE '2025-01-01'
   AND f.order_date < DATE '2025-02-01'
 GROUP BY f.order_date, c.customer_region;
