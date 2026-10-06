-- The caller supplies session-local stage_sales in the same COPY/CALL transaction.
-- No explicit COMMIT/TRUNCATE is used: validation failure rolls back the whole load.
CREATE OR REPLACE PROCEDURE etl.load_sales(
    p_batch_id VARCHAR,
    p_source_uri VARCHAR
)
AS $$
DECLARE
    v_existing_uri VARCHAR(2048);
    v_stage_count BIGINT;
    v_update_count BIGINT;
    v_insert_count BIGINT;
BEGIN
    IF p_batch_id IS NULL
       OR LENGTH(p_batch_id) <> 64
       OR p_batch_id !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'batch_id must be 64 lowercase hexadecimal characters';
    END IF;

    IF p_source_uri IS NULL
       OR LENGTH(p_source_uri) > 2048
       OR p_source_uri !~ '^s3://[^/]+/.+$' THEN
        RAISE EXCEPTION 'source_uri must be an object s3:// URI no longer than 2048 characters';
    END IF;

    -- This first warehouse lock serializes the ledger check, data changes, and
    -- success record; without it, concurrent writers could both accept a batch.
    LOCK TABLE etl.load_history;

    -- A repeated batch and URI is an idempotent no-op; reusing its ID for a
    -- different source is rejected to preserve the audit trail.
    SELECT source_uri
      INTO v_existing_uri
      FROM etl.load_history
     WHERE batch_id = p_batch_id;

    IF v_existing_uri IS NOT NULL THEN
        IF v_existing_uri <> p_source_uri THEN
            RAISE EXCEPTION 'batch_id already exists with a different source_uri';
        END IF;
        RAISE INFO 'batch_id % was already loaded; replay is a no-op', p_batch_id;
        RETURN;
    END IF;

    -- Require a nonempty, valid batch before any warehouse mutation so a bad
    -- stage cannot produce a partial current-state load.
    SELECT COUNT(*) INTO v_stage_count FROM stage_sales;
    IF v_stage_count = 0 THEN
        RAISE EXCEPTION 'stage_sales is empty';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM stage_sales
         WHERE BTRIM(order_id) = ''
            OR line_id <= 0
            OR customer_id <= 0
            OR BTRIM(customer_name) = ''
            OR BTRIM(customer_region) = ''
            OR product_id <= 0
            OR BTRIM(product_name) = ''
            OR BTRIM(category) = ''
            OR quantity < 0
            OR unit_price < 0
            OR discount_amount < 0
            OR discount_amount > quantity * unit_price
            OR updated_at < order_timestamp
    ) THEN
        RAISE EXCEPTION 'stage_sales contains a row that violates retail sales quality rules';
    END IF;

    -- Duplicate snapshots are allowed only when the complete row is identical.
    -- Conflicting equal-time versions cannot be selected safely, so fail rather
    -- than let the tie-break ordering invent a preferred business value.
    IF EXISTS (
        SELECT 1
          FROM stage_sales a
          JOIN stage_sales b
            ON a.order_id = b.order_id
           AND a.line_id = b.line_id
           AND a.updated_at = b.updated_at
           AND (
                a.order_timestamp <> b.order_timestamp
             OR a.customer_id <> b.customer_id
             OR a.customer_name <> b.customer_name
             OR a.customer_region <> b.customer_region
             OR a.product_id <> b.product_id
             OR a.product_name <> b.product_name
             OR a.category <> b.category
             OR a.quantity <> b.quantity
             OR a.unit_price <> b.unit_price
             OR a.discount_amount <> b.discount_amount
           )
    ) THEN
        RAISE EXCEPTION 'stage_sales has conflicting order-line snapshots with the same updated_at';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM stage_sales a
          JOIN stage_sales b
            ON a.customer_id = b.customer_id
           AND a.updated_at = b.updated_at
           AND (
                a.customer_name <> b.customer_name
             OR a.customer_region <> b.customer_region
           )
    ) THEN
        RAISE EXCEPTION 'stage_sales has conflicting customer attributes with the same updated_at';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM stage_sales a
          JOIN stage_sales b
            ON a.product_id = b.product_id
           AND a.updated_at = b.updated_at
           AND (
                a.product_name <> b.product_name
             OR a.category <> b.category
           )
    ) THEN
        RAISE EXCEPTION 'stage_sales has conflicting product attributes with the same updated_at';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM stage_sales s
          JOIN warehouse.fact_sales f
            ON f.order_id = s.order_id
           AND f.line_id = s.line_id
           AND f.updated_at = s.updated_at
         WHERE f.order_timestamp <> s.order_timestamp
            OR f.customer_id <> s.customer_id
            OR f.product_id <> s.product_id
            OR f.quantity <> s.quantity
            OR f.unit_price <> s.unit_price
            OR f.discount_amount <> s.discount_amount
    ) THEN
        RAISE EXCEPTION 'stage_sales conflicts with a stored order-line snapshot at the same updated_at';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM stage_sales s
          JOIN warehouse.dim_customer d
            ON d.customer_id = s.customer_id
           AND d.source_updated_at = s.updated_at
         WHERE d.customer_name <> s.customer_name
            OR d.customer_region <> s.customer_region
    ) THEN
        RAISE EXCEPTION 'stage_sales conflicts with stored customer attributes at the same updated_at';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM stage_sales s
          JOIN warehouse.dim_product d
            ON d.product_id = s.product_id
           AND d.source_updated_at = s.updated_at
         WHERE d.product_name <> s.product_name
            OR d.category <> s.category
    ) THEN
        RAISE EXCEPTION 'stage_sales conflicts with stored product attributes at the same updated_at';
    END IF;

    -- Dimensions are Type 1 current-state lookups: apply only the newest source
    -- attributes and never let an older or equal-time snapshot overwrite them.
    -- The attribute ordering makes selection repeatable when a key has multiple
    -- snapshots; equal-time conflicting attributes were rejected above.
    UPDATE warehouse.dim_customer
       SET customer_name = source.customer_name,
           customer_region = source.customer_region,
           source_updated_at = source.updated_at
      FROM (
            SELECT customer_id, customer_name, customer_region, updated_at
              FROM stage_sales AS staged
             QUALIFY ROW_NUMBER() OVER (
                 PARTITION BY customer_id
                 ORDER BY updated_at DESC, customer_name DESC, customer_region DESC
             ) = 1
      ) AS source
     WHERE warehouse.dim_customer.customer_id = source.customer_id
       AND source.updated_at > warehouse.dim_customer.source_updated_at;

    INSERT INTO warehouse.dim_customer (
        customer_id, customer_name, customer_region, source_updated_at
    )
    SELECT source.customer_id, source.customer_name, source.customer_region, source.updated_at
      FROM (
            SELECT customer_id, customer_name, customer_region, updated_at
              FROM stage_sales AS staged
             QUALIFY ROW_NUMBER() OVER (
                 PARTITION BY customer_id
                 ORDER BY updated_at DESC, customer_name DESC, customer_region DESC
             ) = 1
      ) AS source
     WHERE NOT EXISTS (
         SELECT 1
           FROM warehouse.dim_customer target
          WHERE target.customer_id = source.customer_id
     );

    UPDATE warehouse.dim_product
       SET product_name = source.product_name,
           category = source.category,
           source_updated_at = source.updated_at
      FROM (
            SELECT product_id, product_name, category, updated_at
              FROM stage_sales AS staged
             QUALIFY ROW_NUMBER() OVER (
                 PARTITION BY product_id
                 ORDER BY updated_at DESC, product_name DESC, category DESC
             ) = 1
      ) AS source
     WHERE warehouse.dim_product.product_id = source.product_id
       AND source.updated_at > warehouse.dim_product.source_updated_at;

    INSERT INTO warehouse.dim_product (
        product_id, product_name, category, source_updated_at
    )
    SELECT source.product_id, source.product_name, source.category, source.updated_at
      FROM (
            SELECT product_id, product_name, category, updated_at
              FROM stage_sales AS staged
             QUALIFY ROW_NUMBER() OVER (
                 PARTITION BY product_id
                 ORDER BY updated_at DESC, product_name DESC, category DESC
             ) = 1
      ) AS source
     WHERE NOT EXISTS (
         SELECT 1
           FROM warehouse.dim_product target
          WHERE target.product_id = source.product_id
     );

    -- Add only dates present in this batch. This is a sparse date dimension;
    -- reporting views therefore do not imply zero-activity dates.
    INSERT INTO warehouse.dim_date (
        date_key, date_value, calendar_year, calendar_quarter, month_number,
        month_name, day_of_month, day_of_week, day_name, iso_week_number, is_weekend
    )
    SELECT TO_CHAR(d.order_date, 'YYYYMMDD')::INTEGER,
           d.order_date,
           DATE_PART(year, d.order_date)::SMALLINT,
           DATE_PART(quarter, d.order_date)::SMALLINT,
           DATE_PART(month, d.order_date)::SMALLINT,
           TRIM(TO_CHAR(d.order_date, 'Month')),
           DATE_PART(day, d.order_date)::SMALLINT,
           DATE_PART(dow, d.order_date)::SMALLINT,
           TRIM(TO_CHAR(d.order_date, 'Day')),
           DATE_PART(week, d.order_date)::SMALLINT,
           DATE_PART(dow, d.order_date) IN (0, 6)
      FROM (
            SELECT DISTINCT order_timestamp::DATE AS order_date
              FROM stage_sales
      ) AS d
     WHERE NOT EXISTS (
         SELECT 1
           FROM warehouse.dim_date existing
          WHERE existing.date_value = d.order_date
     );

    -- Reduce stage to its latest snapshot per order line. The remaining
    -- ordering columns provide deterministic selection, while validation above
    -- guarantees equal-updated_at rows cannot disagree on the line contents.
    UPDATE warehouse.fact_sales AS target
       SET order_timestamp = source.order_timestamp,
           order_date = source.order_timestamp::DATE,
           customer_id = source.customer_id,
           product_id = source.product_id,
           quantity = source.quantity,
           unit_price = source.unit_price,
           discount_amount = source.discount_amount,
           gross_amount = source.quantity::DECIMAL(18,0) * source.unit_price,
           net_amount = source.quantity::DECIMAL(18,0) * source.unit_price - source.discount_amount,
           updated_at = source.updated_at,
           loaded_at = GETDATE(),
           batch_id = p_batch_id
      FROM (
            SELECT order_id, line_id, order_timestamp, customer_id, product_id,
                   quantity, unit_price, discount_amount, updated_at
              FROM stage_sales AS staged
             QUALIFY ROW_NUMBER() OVER (
                 PARTITION BY order_id, line_id
                 ORDER BY updated_at DESC, order_timestamp DESC, customer_id DESC,
                          customer_name DESC, customer_region DESC, product_id DESC,
                          product_name DESC, category DESC, quantity DESC, unit_price DESC,
                          discount_amount DESC
             ) = 1
      ) AS source
     WHERE target.order_id = source.order_id
       AND target.line_id = source.line_id
       AND source.updated_at > target.updated_at;
    -- Counts below reflect changed/new current rows, not all staged snapshots:
    -- stale rows and exact replays are intentionally ignored.
    GET DIAGNOSTICS v_update_count = ROW_COUNT;

    INSERT INTO warehouse.fact_sales (
        order_id, line_id, order_timestamp, order_date, customer_id, product_id,
        quantity, unit_price, discount_amount, gross_amount, net_amount,
        updated_at, loaded_at, batch_id
    )
    SELECT source.order_id, source.line_id, source.order_timestamp,
           source.order_timestamp::DATE, source.customer_id, source.product_id,
           source.quantity, source.unit_price, source.discount_amount,
           source.quantity::DECIMAL(18,0) * source.unit_price,
           source.quantity::DECIMAL(18,0) * source.unit_price - source.discount_amount,
           source.updated_at, GETDATE(), p_batch_id
      FROM (
            SELECT order_id, line_id, order_timestamp, customer_id, product_id,
                   quantity, unit_price, discount_amount, updated_at
              FROM stage_sales AS staged
             QUALIFY ROW_NUMBER() OVER (
                 PARTITION BY order_id, line_id
                 ORDER BY updated_at DESC, order_timestamp DESC, customer_id DESC,
                          customer_name DESC, customer_region DESC, product_id DESC,
                          product_name DESC, category DESC, quantity DESC, unit_price DESC,
                          discount_amount DESC
             ) = 1
      ) AS source
     WHERE NOT EXISTS (
         SELECT 1
           FROM warehouse.fact_sales target
          WHERE target.order_id = source.order_id
            AND target.line_id = source.line_id
     );
    GET DIAGNOSTICS v_insert_count = ROW_COUNT;

    -- Record success last so the ledger and data changes commit atomically.
    -- loaded_count measures fact rows inserted or updated, not stage row count.
    INSERT INTO etl.load_history (batch_id, source_uri, loaded_count, loaded_at)
    VALUES (p_batch_id, p_source_uri, v_update_count + v_insert_count, GETDATE());
END;
$$ LANGUAGE plpgsql;
