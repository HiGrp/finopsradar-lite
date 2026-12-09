-- =====================================================================
--  finopsradar-lite: cost of each all-purpose (interactive) cluster,
--  with the settings to look at first (last 30 days, list prices)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage, system.billing.list_prices and
--  system.compute.clusters.
--  Requirements: Unity Catalog, the "billing" and "compute" system schemas
--  enabled, SELECT on them. Run in a SQL warehouse.
--
--  One row per all-purpose cluster that billed in the last 30 days: owner,
--  current configuration (latest row of system.compute.clusters), number
--  of days and hours it billed, 30-day and annualized cost, and a flag on
--  the setting to check first.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount) and cover
--  the Databricks DBU part only: the Azure VMs behind the cluster are
--  billed separately on your Azure invoice.
-- =====================================================================

WITH usage_priced AS (
  SELECT
    u.workspace_id,
    u.usage_metadata.cluster_id                      AS cluster_id,
    u.usage_start_time,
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
    AND u.billing_origin_product = 'ALL_PURPOSE'
    AND u.usage_metadata.cluster_id IS NOT NULL
    AND u.usage_quantity > 0
),
per_cluster AS (
  SELECT
    workspace_id,
    cluster_id,
    count(DISTINCT usage_date)                       AS billed_days,
    count(DISTINCT date_trunc('HOUR', usage_start_time)) AS billed_hours,
    sum(CASE WHEN hour(usage_start_time) >= 20 OR hour(usage_start_time) < 7
             THEN cost_usd ELSE 0 END)               AS night_cost_usd,
    sum(cost_usd)                                    AS cost_usd
  FROM usage_priced
  GROUP BY workspace_id, cluster_id
),
cluster_config AS (
  -- system.compute.clusters keeps one row per configuration change:
  -- take the latest one for each cluster.
  SELECT *
  FROM system.compute.clusters
  QUALIFY row_number() OVER (PARTITION BY workspace_id, cluster_id
                             ORDER BY change_time DESC) = 1
)
SELECT
  pc.workspace_id,
  pc.cluster_id,
  c.cluster_name,
  c.owned_by,
  c.dbr_version,
  c.worker_node_type,
  coalesce(cast(c.worker_count AS STRING),
           concat(c.min_autoscale_workers, '-', c.max_autoscale_workers))
                                                    AS workers,
  c.auto_termination_minutes,
  pc.billed_days,
  pc.billed_hours,                                  -- out of 720
  round(pc.cost_usd, 0)                             AS cost_30d_usd,
  round(100 * pc.night_cost_usd / pc.cost_usd, 0)   AS pct_cost_20h_7h,
  round(pc.cost_usd * 365 / 30, 0)                  AS annualized_usd,
  CASE
    WHEN c.delete_time IS NOT NULL                  THEN 'deleted since'
    WHEN coalesce(c.auto_termination_minutes, 0) = 0
                                                    THEN 'no auto-termination: set 30-60 min'
    WHEN c.auto_termination_minutes > 60            THEN 'auto-termination over 60 min'
    WHEN pc.night_cost_usd > 0.3 * pc.cost_usd      THEN 'over 30% of cost at night: scheduled work? move it to a job cluster'
    WHEN c.worker_count IS NOT NULL AND c.worker_count >= 4
                                                    THEN 'fixed size, 4+ workers: consider autoscaling'
    ELSE ''
  END                                               AS flag
FROM per_cluster pc
LEFT JOIN cluster_config c
  ON  pc.workspace_id = c.workspace_id
  AND pc.cluster_id   = c.cluster_id
ORDER BY pc.cost_usd DESC
LIMIT 50;

-- How to read it:
--  * all-purpose DBUs cost almost twice the Jobs DBU (Azure Premium list
--    prices); work that runs at night on an interactive cluster is usually
--    a scheduled notebook that belongs on a job cluster;
--  * auto-termination of 30 to 60 minutes covers a lunch break without
--    paying for the night;
--  * hours are in UTC (the time zone of system.billing.usage), so shift
--    the 20h-7h window if your teams are far from UTC;
--  * the Azure VM cost (often as much as the DBU cost) comes on top: a
--    cluster that bills 300 hours here also runs its VMs for 300 hours.
