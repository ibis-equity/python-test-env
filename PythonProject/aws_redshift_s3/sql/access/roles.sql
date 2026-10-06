-- Run once as a database administrator after the numbered bootstrap.
-- CREATE ROLE is intentionally explicit; do not rerun without checking whether
-- the roles already exist in the target database.
-- Loader permissions are limited to staging reads, ETL execution, and the
-- warehouse writes needed by the procedure; readers see only reporting views.
CREATE ROLE retail_loader;
CREATE ROLE retail_reader;

GRANT USAGE ON SCHEMA staging TO ROLE retail_loader;
GRANT USAGE ON SCHEMA etl TO ROLE retail_loader;
GRANT USAGE ON SCHEMA warehouse TO ROLE retail_loader;
GRANT SELECT ON TABLE staging.sales TO ROLE retail_loader;
GRANT EXECUTE ON PROCEDURE etl.load_sales(VARCHAR, VARCHAR) TO ROLE retail_loader;
GRANT SELECT, INSERT, UPDATE ON TABLE warehouse.dim_customer TO ROLE retail_loader;
GRANT SELECT, INSERT, UPDATE ON TABLE warehouse.dim_product TO ROLE retail_loader;
GRANT SELECT, INSERT ON TABLE warehouse.dim_date TO ROLE retail_loader;
GRANT SELECT, INSERT, UPDATE ON TABLE warehouse.fact_sales TO ROLE retail_loader;
GRANT SELECT, INSERT ON TABLE etl.load_history TO ROLE retail_loader;

GRANT USAGE ON SCHEMA reporting TO ROLE retail_reader;
GRANT SELECT ON TABLE reporting.sales_detail TO ROLE retail_reader;
GRANT SELECT ON TABLE reporting.daily_sales TO ROLE retail_reader;
GRANT SELECT ON TABLE reporting.monthly_sales_trend TO ROLE retail_reader;
GRANT SELECT ON TABLE reporting.customer_cohort_retention TO ROLE retail_reader;

-- Map actual database users separately, for example:
-- GRANT ROLE retail_loader TO svc_retail_loader;
-- GRANT ROLE retail_reader TO bi_analyst;
--
-- The runtime's initial managed-admin identity is a superuser and can bootstrap
-- and load. A least-privilege runtime identity must be configured with this role
-- AND ownership of etl.load_history: the procedure's exclusive table lock is
-- required for serialized writers, and ordinary table grants do not confer
-- table ownership. After creating the service user, transfer the ledger table:
-- ALTER TABLE etl.load_history OWNER TO svc_retail_loader;
-- Keep database grants separate from AWS Data API/IAM grants.
