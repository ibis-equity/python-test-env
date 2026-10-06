-- Each result set reports violations. A clean result has zero rows.
-- The transactional loader validates its session-local stage before mutation.
-- These warehouse checks can be run independently after loads; Redshift does
-- not enforce the business-key uniqueness and referential rules shown here.
SELECT 'fact_business_rules' AS check_name, order_id AS business_key, line_id
  FROM warehouse.fact_sales
 WHERE BTRIM(order_id) = ''
    OR line_id <= 0
    OR customer_id <= 0
    OR product_id <= 0
    OR quantity < 0
    OR unit_price < 0
    OR discount_amount < 0
    OR discount_amount > quantity * unit_price
    OR updated_at < order_timestamp
    OR gross_amount <> quantity::DECIMAL(18,0) * unit_price
    OR net_amount <> gross_amount - discount_amount;

SELECT 'empty_dimension_attributes' AS check_name,
       customer_id AS dimension_id
  FROM warehouse.dim_customer
 WHERE BTRIM(customer_name) = '' OR BTRIM(customer_region) = '';

SELECT 'empty_product_attributes' AS check_name,
       product_id AS dimension_id
  FROM warehouse.dim_product
 WHERE BTRIM(product_name) = '' OR BTRIM(category) = '';

SELECT 'duplicate_current_fact_key' AS check_name,
       order_id AS business_key,
       line_id,
       COUNT(*) AS row_count
  FROM warehouse.fact_sales
 GROUP BY order_id, line_id
HAVING COUNT(*) > 1;

SELECT 'fact_missing_customer' AS check_name, f.order_id AS business_key, f.customer_id AS dimension_id
  FROM warehouse.fact_sales f
  LEFT JOIN warehouse.dim_customer d ON d.customer_id = f.customer_id
 WHERE d.customer_id IS NULL;

SELECT 'fact_missing_product' AS check_name, f.order_id AS business_key, f.product_id AS dimension_id
  FROM warehouse.fact_sales f
  LEFT JOIN warehouse.dim_product d ON d.product_id = f.product_id
 WHERE d.product_id IS NULL;

SELECT 'fact_missing_date' AS check_name, f.order_id AS business_key, f.order_date
  FROM warehouse.fact_sales f
  LEFT JOIN warehouse.dim_date d ON d.date_value = f.order_date
 WHERE d.date_value IS NULL;

SELECT 'duplicate_customer_dimension' AS check_name,
       customer_id AS dimension_id,
       COUNT(*) AS row_count
  FROM warehouse.dim_customer
 GROUP BY customer_id
HAVING COUNT(*) > 1;

SELECT 'duplicate_product_dimension' AS check_name,
       product_id AS dimension_id,
       COUNT(*) AS row_count
  FROM warehouse.dim_product
 GROUP BY product_id
HAVING COUNT(*) > 1;

SELECT 'duplicate_date_dimension' AS check_name,
       date_value AS dimension_date,
       COUNT(*) AS row_count
  FROM warehouse.dim_date
 GROUP BY date_value
HAVING COUNT(*) > 1;

SELECT 'invalid_load_history' AS check_name, batch_id AS business_key
  FROM etl.load_history
 WHERE LENGTH(batch_id) <> 64
    OR batch_id !~ '^[0-9a-f]{64}$'
    OR LEFT(source_uri, 5) <> 's3://'
    OR loaded_count < 0;

SELECT 'duplicate_load_history_batch' AS check_name,
       batch_id AS business_key,
       COUNT(*) AS row_count
  FROM etl.load_history
 GROUP BY batch_id
HAVING COUNT(*) > 1;

-- Duplicate input snapshots and same-timestamp conflicts are checked against
-- the session-local stage by etl.load_sales before it changes warehouse tables.
