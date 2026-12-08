-- =====================================================================
--  finopsradar-lite: cost of each SQL warehouse, with its settings
--  (last 30 days, list prices)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage, system.billing.list_prices and
--  system.compute.warehouses.
--  Requirements: Unity Catalog, the "billing" and "compute" system
--  schemas enabled, SELECT on them. Run in a SQL warehouse.
--
--  One row per SQL warehouse that billed in the last 30 days: name, type,
--  size, scaling range, auto-stop, 30-day cost and annualized cost.
--  The "flag" column points at the setting to look at first.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount).
-- =====================================================================

WITH cost AS (
  SELECT
    u.workspace_id,
    u.usage_metadata.warehouse_id                    AS warehouse_id,
    sum(u.usage_quantity)                            AS dbus,
    sum(u.usage_quantity * p.pricing.default)        AS cost_usd,
    count(DISTINCT u.usage_date)                     AS active_days
  FROM system.billing.usage u
  JOIN system.billing.list_prices p
    ON  u.sku_name   = p.sku_name
    AND u.cloud      = p.cloud
    AND u.usage_unit = p.usage_unit
    AND u.usage_end_time >= p.price_start_time
    AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
  WHERE u.usage_date >= date_sub(current_date(), 30)
    AND u.usage_metadata.warehouse_id IS NOT NULL
  GROUP BY ALL
),
wh AS (
  -- system.compute.warehouses keeps one row per change: take the latest
  SELECT *
  FROM system.compute.warehouses
  QUALIFY row_number() OVER (PARTITION BY workspace_id, warehouse_id
                             ORDER BY change_time DESC) = 1
)
SELECT
  c.workspace_id,
  c.warehouse_id,
  w.warehouse_name,
  w.warehouse_type,                 -- CLASSIC, PRO or SERVERLESS
  w.warehouse_size,
  w.min_clusters,
  w.max_clusters,
  w.auto_stop_minutes,
  c.active_days,
  round(c.dbus, 0)                  AS dbus_30d,
  round(c.cost_usd, 0)              AS cost_30d_usd,
  round(c.cost_usd * 365 / 30, 0)   AS annualized_usd,
  CASE
    WHEN w.delete_time IS NOT NULL                  THEN 'deleted since'
    WHEN w.auto_stop_minutes = 0                    THEN 'auto-stop disabled'
    WHEN w.warehouse_type = 'SERVERLESS'
         AND w.auto_stop_minutes > 10               THEN 'serverless auto-stop > 10 min'
    WHEN w.warehouse_type <> 'SERVERLESS'
         AND w.auto_stop_minutes > 30               THEN 'auto-stop > 30 min'
    WHEN w.min_clusters > 1                         THEN 'min clusters > 1'
    WHEN w.warehouse_type = 'CLASSIC'               THEN 'classic: compare with pro/serverless'
    ELSE ''
  END                               AS flag
FROM cost c
LEFT JOIN wh w
  ON  c.workspace_id = w.workspace_id
  AND c.warehouse_id = w.warehouse_id
ORDER BY c.cost_usd DESC
LIMIT 50;

-- How to read it:
--  * auto-stop is billed idle time: serverless warehouses start in seconds,
--    so 5 to 10 minutes is usually enough; classic and pro warehouses take
--    longer to start, keep them shorter only if users accept the wait;
--  * min_clusters above 1 keeps several clusters billing even when a single
--    one would carry the load: check the query queue before raising it;
--  * a large size with few active days is often a warehouse sized for one
--    heavy dashboard: try one size down and watch query duration;
--  * warehouse_name is empty when the warehouse has no row in
--    system.compute.warehouses yet (recently enabled schema).
