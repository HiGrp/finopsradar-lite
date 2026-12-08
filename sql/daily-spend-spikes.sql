-- =====================================================================
--  finopsradar-lite: days where Databricks spend jumped
--  (last 45 days, per workspace and product)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage and system.billing.list_prices.
--  Requirements: Unity Catalog, the "billing" system schema enabled,
--  SELECT on it. Run in a SQL warehouse.
--
--  A day is flagged when its spend is at least 1.5 times the average of
--  the 7 previous days with usage, and at least 50 USD above it (so tiny
--  workspaces do not flood the result). Change both thresholds in params.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount).
-- =====================================================================

WITH params AS (
  SELECT 1.5 AS ratio_min,     -- <== spike = spend >= ratio_min x baseline
         50  AS extra_min_usd  -- <== and at least this much above baseline
),
daily AS (
  SELECT
    u.workspace_id,
    u.billing_origin_product                         AS product,
    u.usage_date,
    sum(u.usage_quantity * p.pricing.default)        AS cost_usd
  FROM system.billing.usage u
  JOIN system.billing.list_prices p
    ON  u.sku_name   = p.sku_name
    AND u.cloud      = p.cloud
    AND u.usage_unit = p.usage_unit
    AND u.usage_end_time >= p.price_start_time
    AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
  WHERE u.usage_date >= date_sub(current_date(), 45)
    AND u.usage_date <  current_date()          -- today is still incomplete
  GROUP BY ALL
),
with_baseline AS (
  SELECT
    *,
    avg(cost_usd) OVER w   AS baseline_usd,
    count(*)      OVER w   AS baseline_days
  FROM daily
  WINDOW w AS (PARTITION BY workspace_id, product
               ORDER BY usage_date
               ROWS BETWEEN 7 PRECEDING AND 1 PRECEDING)
)
SELECT
  b.usage_date,
  b.workspace_id,
  b.product,
  round(b.cost_usd, 0)                        AS cost_usd,
  round(b.baseline_usd, 0)                    AS baseline_7d_usd,
  round(try_divide(b.cost_usd, b.baseline_usd), 1) AS x_baseline,
  round(b.cost_usd - b.baseline_usd, 0)       AS extra_usd
FROM with_baseline b
CROSS JOIN params k
WHERE b.baseline_days = 7
  AND b.cost_usd >= k.ratio_min * b.baseline_usd
  AND b.cost_usd - b.baseline_usd >= k.extra_min_usd
ORDER BY extra_usd DESC
LIMIT 50;

-- How to read it:
--  * a single spike is often a backfill or a one-off job: check it was
--    expected, then move on;
--  * the same workspace and product flagged on several days in a row
--    usually means a new baseline: a cluster left running, a warehouse
--    whose auto-stop was raised, a job schedule that got tighter;
--  * to see what ran that day, filter system.billing.usage on that
--    usage_date, workspace_id and billing_origin_product, and group by
--    usage_metadata.cluster_id, usage_metadata.warehouse_id and
--    usage_metadata.job_id.
