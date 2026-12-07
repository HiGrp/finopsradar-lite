-- =====================================================================
--  finopsradar-lite: top 3 Databricks cost leaks (free version)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. It only reads the billing and compute system tables
--  (system.billing.*, system.compute.*) and job run history
--  (system.lakeflow.*). It reads none of your business
--  data and writes nothing (the temporary view lives in your session).
--
--  Requirements: Unity Catalog, the "billing", "compute" and "lakeflow"
--  system schemas enabled, SELECT on them. Run in a SQL warehouse or a SQL
--  notebook.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount) over
--  the last 30 days. Savings are ESTIMATES based on cautious
--  assumptions, written next to each query.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 0. Cost per usage record (last 30 days, list price)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TEMPORARY VIEW frr_usage_cost AS
SELECT
  u.workspace_id,
  u.usage_date,
  u.usage_start_time,
  u.sku_name,
  u.billing_origin_product,
  u.usage_metadata.cluster_id   AS cluster_id,
  u.usage_metadata.warehouse_id AS warehouse_id,
  u.usage_metadata.job_id       AS job_id,
  u.usage_quantity,
  u.usage_quantity * p.pricing.default AS cost_usd
FROM system.billing.usage u
JOIN system.billing.list_prices p
  ON  u.sku_name   = p.sku_name
  AND u.cloud      = p.cloud
  AND u.usage_unit = p.usage_unit
  AND u.usage_end_time >= p.price_start_time
  AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
WHERE u.usage_date >= date_sub(current_date(), 30);


-- ---------------------------------------------------------------------
-- Where the money goes: spend by product (last 30 days)
-- ---------------------------------------------------------------------
SELECT
  billing_origin_product,
  round(sum(cost_usd), 0) AS cost_30d_usd,
  round(100 * sum(cost_usd) / sum(sum(cost_usd)) OVER (), 1) AS pct
FROM frr_usage_cost
GROUP BY billing_origin_product
ORDER BY cost_30d_usd DESC;


-- ---------------------------------------------------------------------
-- 1. Scheduled jobs running on all-purpose clusters
--    All-purpose (interactive) compute costs much more per DBU than
--    jobs compute (about 45% less on Jobs at Azure Premium list prices).
--    Billing records do not carry a job_id when a job runs on an
--    all-purpose cluster, so the job runs are matched to the clusters
--    through system.lakeflow.job_task_run_timeline.
--    job_cost_30d_usd = cluster cost x share of its active hours with a
--    job task running (an approximation: a shared cluster cannot be
--    split exactly). Assumed saving: 40% of that share by moving these
--    jobs to job clusters.
-- ---------------------------------------------------------------------
WITH ap_clusters AS (
  -- all-purpose clusters (created from the UI or the API)
  SELECT workspace_id, cluster_id
  FROM system.compute.clusters
  WHERE cluster_source IN ('UI', 'API')
  QUALIFY row_number() OVER (PARTITION BY workspace_id, cluster_id ORDER BY change_time DESC) = 1
),
task_runs AS (
  -- job task runs of the last 30 days that ran on those clusters
  SELECT r.workspace_id, r.job_id, r.period_start_time, r.cluster_id
  FROM (
    SELECT workspace_id, job_id, period_start_time, explode(compute_ids) AS cluster_id
    FROM system.lakeflow.job_task_run_timeline
    WHERE period_start_time >= date_sub(current_date(), 30)
  ) r
  JOIN ap_clusters c ON c.workspace_id = r.workspace_id AND c.cluster_id = r.cluster_id
),
job_hours AS (
  SELECT workspace_id, cluster_id,
         count(DISTINCT date_trunc('HOUR', period_start_time)) AS job_hours
  FROM task_runs
  GROUP BY workspace_id, cluster_id
),
ap_cost AS (
  SELECT workspace_id, cluster_id,
         count(DISTINCT date_trunc('HOUR', usage_start_time)) AS active_hours,
         sum(cost_usd) AS cost_usd
  FROM frr_usage_cost
  WHERE billing_origin_product = 'ALL_PURPOSE'
  GROUP BY workspace_id, cluster_id
)
SELECT
  'Jobs on all-purpose clusters'                    AS leak,
  (SELECT count(DISTINCT workspace_id, job_id) FROM task_runs) AS jobs,
  count(*)                                          AS clusters,
  round(sum(a.cost_usd), 0)                         AS clusters_cost_30d_usd,
  round(sum(a.cost_usd * least(1, j.job_hours / a.active_hours)), 0)             AS job_cost_30d_usd,
  round(sum(a.cost_usd * least(1, j.job_hours / a.active_hours)) * 0.40, 0)      AS est_saving_30d_usd,
  round(sum(a.cost_usd * least(1, j.job_hours / a.active_hours)) * 0.40 * 12, 0) AS est_saving_year_usd
FROM job_hours j
JOIN ap_cost a ON a.workspace_id = j.workspace_id AND a.cluster_id = j.cluster_id;


-- ---------------------------------------------------------------------
-- 2. Interactive clusters with no auto-termination (or > 60 min)
--    A cluster left running after use bills for nothing.
--    Assumed saving: 20% of these clusters' cost with auto-termination
--    set to 20-30 minutes.
-- ---------------------------------------------------------------------
WITH current_clusters AS (
  SELECT *
  FROM system.compute.clusters
  QUALIFY row_number() OVER (PARTITION BY cluster_id ORDER BY change_time DESC) = 1
)
SELECT
  'Clusters without auto-termination (or > 60 min)' AS leak,
  count(DISTINCT c.cluster_id)           AS clusters,
  round(sum(u.cost_usd), 0)              AS cost_30d_usd,
  round(sum(u.cost_usd) * 0.20, 0)       AS est_saving_30d_usd,
  round(sum(u.cost_usd) * 0.20 * 12, 0)  AS est_saving_year_usd
FROM current_clusters c
JOIN frr_usage_cost u ON u.cluster_id = c.cluster_id
WHERE c.delete_time IS NULL
  AND c.cluster_source IN ('UI', 'API')
  AND (c.auto_termination_minutes IS NULL
       OR c.auto_termination_minutes = 0
       OR c.auto_termination_minutes > 60);


-- ---------------------------------------------------------------------
-- 3. SQL warehouses with a long auto-stop (> 10 min)
--    A warehouse that waits 30-60 min before stopping bills every idle
--    period. Assumed saving: 15% of these warehouses' cost with
--    auto-stop at 5-10 minutes.
-- ---------------------------------------------------------------------
WITH current_warehouses AS (
  SELECT *
  FROM system.compute.warehouses
  QUALIFY row_number() OVER (PARTITION BY warehouse_id ORDER BY change_time DESC) = 1
)
SELECT
  'SQL warehouses with auto-stop > 10 min' AS leak,
  count(DISTINCT w.warehouse_id)         AS warehouses,
  round(sum(u.cost_usd), 0)              AS cost_30d_usd,
  round(sum(u.cost_usd) * 0.15, 0)       AS est_saving_30d_usd,
  round(sum(u.cost_usd) * 0.15 * 12, 0)  AS est_saving_year_usd
FROM current_warehouses w
JOIN frr_usage_cost u ON u.warehouse_id = w.warehouse_id
WHERE w.delete_time IS NULL
  AND (w.auto_stop_minutes IS NULL
       OR w.auto_stop_minutes = 0
       OR w.auto_stop_minutes > 10);


-- ---------------------------------------------------------------------
-- For scale: total Databricks spend over the last 30 days
-- ---------------------------------------------------------------------
SELECT round(sum(cost_usd), 0) AS total_spend_30d_usd_list_price
FROM frr_usage_cost;
