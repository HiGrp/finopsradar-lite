-- =====================================================================
--  finopsradar-lite: serverless spend per job, notebook and pipeline
--  (last 30 days, list prices), with the week-over-week trend
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage and system.billing.list_prices.
--  Requirements: Unity Catalog, the "billing" system schema enabled,
--  SELECT on it. Run in a SQL warehouse.
--
--  Serverless compute has no cluster to look at: no size, no
--  auto-termination, nothing to tune in the UI. Spend grows quietly, one
--  job or notebook at a time. This query lists the 50 serverless items
--  (job, notebook, pipeline, or "other") that cost the most over 30 days,
--  with who runs them, the last 7 days against the 7 days before, and a
--  flag when spend jumps or when a notebook bills almost every day.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount).
-- =====================================================================

WITH usage_priced AS (
  SELECT
    u.workspace_id,
    u.billing_origin_product                         AS product,
    CASE
      WHEN u.usage_metadata.job_id      IS NOT NULL THEN 'job'
      WHEN u.usage_metadata.dlt_pipeline_id IS NOT NULL THEN 'pipeline'
      WHEN u.usage_metadata.notebook_id IS NOT NULL THEN 'notebook'
      ELSE 'other'
    END                                              AS item_type,
    coalesce(u.usage_metadata.job_id,
             u.usage_metadata.dlt_pipeline_id,
             u.usage_metadata.notebook_id,
             '-')                                    AS item_id,
    coalesce(u.usage_metadata.job_name,
             u.usage_metadata.notebook_path)         AS item_name,
    u.identity_metadata.run_as                       AS run_as,
    u.usage_date,
    u.usage_quantity * p.pricing.default             AS cost_usd
  FROM system.billing.usage u
  JOIN system.billing.list_prices p
    ON  u.sku_name   = p.sku_name
    AND u.cloud      = p.cloud
    AND u.usage_unit = p.usage_unit
    AND u.usage_end_time >= p.price_start_time
    AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
  WHERE u.usage_date >= date_sub(current_date(), 30)
    AND u.product_features.is_serverless = true
    AND u.billing_origin_product <> 'SQL'          -- SQL warehouses: see sql-warehouse-cost.sql
    AND u.billing_origin_product <> 'MODEL_SERVING' -- endpoints: see serving-endpoints-cost.sql
    AND u.usage_quantity > 0
),
per_item AS (
  SELECT
    workspace_id,
    product,
    item_type,
    item_id,
    max(item_name)                                   AS item_name,
    max(run_as)                                      AS run_as,
    count(DISTINCT usage_date)                       AS billed_days,
    sum(cost_usd)                                    AS cost_usd,
    sum(CASE WHEN usage_date >= date_sub(current_date(), 7)
             THEN cost_usd ELSE 0 END)               AS cost_last7_usd,
    sum(CASE WHEN usage_date <  date_sub(current_date(), 7)
              AND usage_date >= date_sub(current_date(), 14)
             THEN cost_usd ELSE 0 END)               AS cost_prev7_usd
  FROM usage_priced
  GROUP BY workspace_id, product, item_type, item_id
)
SELECT
  workspace_id,
  product,
  item_type,
  item_id,
  item_name,
  run_as,
  billed_days,                                      -- out of 30
  round(cost_usd, 0)                                AS cost_30d_usd,
  round(cost_usd * 365 / 30, 0)                     AS annualized_usd,
  round(cost_last7_usd, 0)                          AS cost_last7_usd,
  round(cost_prev7_usd, 0)                          AS cost_prev7_usd,
  CASE
    WHEN cost_prev7_usd > 0 AND cost_last7_usd >= 2 * cost_prev7_usd
                                                    THEN 'spend doubled week over week'
    WHEN cost_prev7_usd = 0 AND cost_last7_usd > 0 AND billed_days > 7
                                                    THEN 'back after a quiet week'
    WHEN item_type = 'notebook' AND billed_days >= 20
                                                    THEN 'notebook billing most days: schedule it as a job?'
    ELSE ''
  END                                               AS flag
FROM per_item
ORDER BY cost_usd DESC
LIMIT 50;

-- How to read it:
--  * a job that doubles week over week usually reads more data than before
--    (a filter or a partition lost) or retries: open its last runs;
--  * a notebook that bills most days is often a manual routine: as a
--    scheduled job it gets a clear owner, retries and a budget policy;
--  * "other" rows have no job, pipeline or notebook id on the billing
--    record (for example some serverless features billed per workspace):
--    group them by product to see where they come from;
--  * run_as is the identity that ran the workload; it can be a service
--    principal id rather than a user name.
