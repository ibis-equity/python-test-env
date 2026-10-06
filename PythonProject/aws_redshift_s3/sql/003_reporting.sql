-- Detail joins dimensions at query time, so customer/product labels reflect
-- their current Type 1 values even for older sales rows.
CREATE OR REPLACE VIEW reporting.sales_detail AS
SELECT f.order_id,
       f.line_id,
       f.order_timestamp,
       f.order_date,
       d.calendar_year,
       d.calendar_quarter,
       d.month_number,
       d.month_name,
       f.customer_id,
       c.customer_name,
       c.customer_region,
       f.product_id,
       p.product_name,
       p.category,
       f.quantity,
       f.unit_price,
       f.gross_amount,
       f.discount_amount,
       f.net_amount,
       f.updated_at,
       f.loaded_at
  FROM warehouse.fact_sales f
  JOIN warehouse.dim_date d
    ON d.date_value = f.order_date
  JOIN warehouse.dim_customer c
    ON c.customer_id = f.customer_id
  JOIN warehouse.dim_product p
    ON p.product_id = f.product_id;

-- One row per date with sales. Dates with no facts are omitted rather than
-- returned with zero totals.
CREATE OR REPLACE VIEW reporting.daily_sales AS
SELECT d.date_value AS order_date,
       d.calendar_year,
       d.calendar_quarter,
       d.month_number,
       d.month_name,
       COUNT(*) AS line_count,
       COUNT(DISTINCT f.order_id) AS order_count,
       COUNT(DISTINCT f.customer_id) AS customer_count,
       SUM(f.quantity) AS units_sold,
       SUM(f.gross_amount) AS gross_sales,
       SUM(f.discount_amount) AS discounts,
       SUM(f.net_amount) AS net_revenue
  FROM warehouse.fact_sales f
  JOIN warehouse.dim_date d
    ON d.date_value = f.order_date
 GROUP BY d.date_value, d.calendar_year, d.calendar_quarter,
          d.month_number, d.month_name;

-- Aggregate observed months first. LAG can point across a missing month, so the
-- calendar-distance test prevents that observation being mislabeled as MoM.
CREATE OR REPLACE VIEW reporting.monthly_sales_trend AS
WITH monthly AS (
    SELECT DATE_TRUNC('month', order_date)::DATE AS sales_month,
           SUM(gross_amount) AS gross_sales,
           SUM(discount_amount) AS discounts,
           SUM(net_amount) AS net_revenue,
           COUNT(DISTINCT order_id) AS order_count,
           COUNT(DISTINCT customer_id) AS customer_count,
           SUM(quantity) AS units_sold
      FROM warehouse.fact_sales
     GROUP BY DATE_TRUNC('month', order_date)::DATE
),
with_previous AS (
    SELECT monthly.*,
           LAG(sales_month) OVER (ORDER BY sales_month) AS prior_observed_month,
           LAG(net_revenue) OVER (ORDER BY sales_month) AS prior_observed_revenue
      FROM monthly
),
with_calendar_previous AS (
    SELECT with_previous.*,
           CASE
               WHEN DATEDIFF(month, prior_observed_month, sales_month) = 1
                   THEN prior_observed_revenue
               ELSE NULL
           END AS prior_month_revenue
      FROM with_previous
)
SELECT sales_month,
       gross_sales,
       discounts,
       net_revenue,
       order_count,
       customer_count,
       units_sold,
       prior_month_revenue,
       CASE
           -- A missing prior calendar month or zero prior revenue has no
           -- meaningful percentage denominator.
           WHEN prior_month_revenue IS NULL OR prior_month_revenue = 0 THEN NULL
           ELSE (net_revenue - prior_month_revenue) / prior_month_revenue
       END AS month_over_month_revenue_change
  FROM with_calendar_previous;

-- A cohort is the customer's first observed purchase month. Activity is
-- distinct by customer and month, so multiple order lines do not inflate
-- retention; only months with observed activity produce rows. Month zero is
-- the initial cohort, and every rate uses the full cohort as its denominator.
CREATE OR REPLACE VIEW reporting.customer_cohort_retention AS
WITH first_purchase AS (
    SELECT customer_id,
           DATE_TRUNC('month', MIN(order_date))::DATE AS cohort_month
      FROM warehouse.fact_sales
     GROUP BY customer_id
),
activity AS (
    SELECT DISTINCT customer_id,
           DATE_TRUNC('month', order_date)::DATE AS activity_month
      FROM warehouse.fact_sales
),
cohort_size AS (
    SELECT cohort_month, COUNT(*) AS customers_in_cohort
      FROM first_purchase
     GROUP BY cohort_month
),
retained AS (
    SELECT first_purchase.cohort_month,
           DATEDIFF(month, first_purchase.cohort_month, activity.activity_month) AS month_number,
           COUNT(*) AS retained_customers
      FROM first_purchase
      JOIN activity USING (customer_id)
     GROUP BY first_purchase.cohort_month,
              DATEDIFF(month, first_purchase.cohort_month, activity.activity_month)
)
SELECT retained.cohort_month,
       retained.month_number,
       cohort_size.customers_in_cohort,
       retained.retained_customers,
       retained.retained_customers::DECIMAL(18,6) / cohort_size.customers_in_cohort
           AS retention_rate
  FROM retained
  JOIN cohort_size USING (cohort_month);
