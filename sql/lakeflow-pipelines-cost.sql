-- =====================================================================
--  finopsradar-lite: what each Lakeflow Declarative Pipeline (DLT) costs
--  (last 30 days, list prices)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage, system.billing.list_prices and
--  system.lakeflow.pipelines.
--  Requirements: Unity Catalog, the "billing" and "lakeflow" system
--  schemas enabled, SELECT on them. Run in a SQL warehouse.
--
--  One row per pipeline: cost over 30 days, edition (Core, Pro, Advanced)
--  read from the SKU, classic or serverless, how many of the 720 hours it
--  billed, and the last 7 days against the 7 before. A flag points at the
--  setting to check first.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount) and cover
--  the Databricks DBU part only: on classic compute the Azure VMs come on
--  top, on your Azure invoice.
-- =====================================================================

WITH usage_priced AS (
  SELECT
    u.workspace_id,
    u.usage_metadata.dlt_pipeline_id                 AS pipeline_id,
    u.sku_name,
    u.usage_date,
    date_trunc('HOUR', u.usage_start_time)           AS usage_hour,
    u.usage_quantity * p.pricing.default             AS cost_usd
  FROM system.billing.usage u
  JOIN system.billing.list_prices p
    ON  u.sku_name   = p.sku_name
    AND u.cloud      = p.cloud
    AND u.usage_unit = p.usage_unit
    AND u.usage_end_time >= p.price_start_time
    AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
  WHERE u.usage_date >= date_sub(current_date(), 30)
    AND u.usage_metadata.dlt_pipeline_id IS NOT NULL
    AND u.usage_quantity > 0
),
per_pipeline AS (
  SELECT
    workspace_id,
    pipeline_id,
    CASE
      WHEN max(CASE WHEN sku_name LIKE '%ADVANCED%' THEN 1 ELSE 0 END) = 1 THEN 'ADVANCED'
      WHEN max(CASE WHEN sku_name LIKE '%PRO%'      THEN 1 ELSE 0 END) = 1 THEN 'PRO'
      WHEN max(CASE WHEN sku_name LIKE '%CORE%'     THEN 1 ELSE 0 END) = 1 THEN 'CORE'
      ELSE 'OTHER'
    END                                              AS edition,
    max(CASE WHEN sku_name LIKE '%SERVERLESS%' THEN 1 ELSE 0 END) = 1
                                                     AS serverless,
    sum(cost_usd)                                    AS cost_usd,
    count(DISTINCT usage_hour)                       AS hours_billed,
    count(DISTINCT usage_date)                       AS days_billed,
    sum(CASE WHEN usage_date >= date_sub(current_date(), 7)
             THEN cost_usd ELSE 0 END)               AS cost_last_7d,
    sum(CASE WHEN usage_date <  date_sub(current_date(), 7)
              AND usage_date >= date_sub(current_date(), 14)
             THEN cost_usd ELSE 0 END)               AS cost_prev_7d
  FROM usage_priced
  GROUP BY 1, 2
),
pipeline_names AS (
  SELECT workspace_id, pipeline_id, name, created_by
  FROM system.lakeflow.pipelines
  QUALIFY row_number() OVER (PARTITION BY workspace_id, pipeline_id
                             ORDER BY change_time DESC) = 1
)
SELECT
  pp.workspace_id,
  pp.pipeline_id,
  n.name                                             AS pipeline_name,
  n.created_by,
  pp.edition,
  CASE WHEN pp.serverless THEN 'serverless' ELSE 'classic' END
                                                     AS compute,
  round(pp.cost_usd, 0)                              AS cost_30d_usd,
  round(pp.cost_usd * 365 / 30, 0)                   AS annualized_usd,
  pp.hours_billed,
  pp.days_billed,
  round(pp.cost_last_7d, 0)                          AS cost_last_7d_usd,
  round(pp.cost_prev_7d, 0)                          AS cost_prev_7d_usd,
  CASE
    WHEN pp.hours_billed >= 600
      THEN 'Bills almost every hour: continuous mode? A triggered schedule is often enough'
    WHEN pp.edition = 'ADVANCED'
      THEN 'Advanced edition: needed only for expectations or CDC; else Pro or Core'
    WHEN pp.cost_prev_7d > 0 AND pp.cost_last_7d >= 2 * pp.cost_prev_7d
      THEN 'Cost doubled in the last 7 days: new tables, full refresh or larger cluster?'
    WHEN NOT pp.serverless AND pp.days_billed >= 25
      THEN 'Classic compute every day: check autoscaling and the cluster policy'
    ELSE ''
  END                                                AS look_at_first
FROM per_pipeline pp
LEFT JOIN pipeline_names n
  ON  pp.workspace_id = n.workspace_id
  AND pp.pipeline_id  = n.pipeline_id
ORDER BY pp.cost_usd DESC
LIMIT 50;

-- How to read it:
--  * hours_billed counts the distinct clock hours with billing (720 for a
--    full 30 days). Close to 720 means the pipeline never stops: if the
--    data only needs to be fresh every hour or every day, a triggered
--    pipeline on a schedule stops paying between updates;
--  * the edition is set per pipeline. Advanced is only needed for data
--    quality expectations or CDC (APPLY CHANGES / AUTO CDC); Pro covers
--    CDC without expectations; Core covers plain streaming ingestion;
--  * a full refresh reprocesses every table from the start: if one shows
--    up as a cost spike, check who triggered it and why;
--  * development mode keeps the cluster alive between updates: switch
--    production pipelines to production mode.
