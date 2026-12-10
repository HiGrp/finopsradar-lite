-- =====================================================================
--  finopsradar-lite: job compute settings that drive the bill
--  (spot vs on-demand workers, Photon, runtime age), per job,
--  last 30 days, list prices
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage, system.billing.list_prices,
--  system.compute.clusters and system.lakeflow.jobs.
--  Requirements: Unity Catalog, the "billing", "compute" and "lakeflow"
--  system schemas enabled, SELECT on them. Run in a SQL warehouse.
--
--  One row per job that billed on classic jobs compute in the last 30
--  days: its cost, the share of that cost on clusters whose workers run
--  on Azure spot VMs, the share billed with Photon, the oldest runtime
--  used, and a flag on the setting to check first.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount) and cover
--  the Databricks DBU part only. Spot does not change the DBU price: it
--  cuts the Azure VM part of the bill, which is on your Azure invoice and
--  is often as large as the DBU part.
-- =====================================================================

WITH usage_priced AS (
  SELECT
    u.workspace_id,
    u.usage_metadata.job_id                          AS job_id,
    u.usage_metadata.cluster_id                      AS cluster_id,
    coalesce(u.product_features.is_photon, false)    AS is_photon,
    u.usage_quantity * p.pricing.default             AS cost_usd
  FROM system.billing.usage u
  JOIN system.billing.list_prices p
    ON  u.sku_name   = p.sku_name
    AND u.cloud      = p.cloud
    AND u.usage_unit = p.usage_unit
    AND u.usage_end_time >= p.price_start_time
    AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
  WHERE u.usage_date >= date_sub(current_date(), 30)
    AND u.billing_origin_product = 'JOBS'
    AND u.sku_name NOT LIKE '%SERVERLESS%'
    AND u.usage_metadata.job_id IS NOT NULL
    AND u.usage_metadata.cluster_id IS NOT NULL
    AND u.usage_quantity > 0
),
cluster_config AS (
  -- Job clusters are created for each run: keep the latest configuration
  -- row of each one.
  SELECT
    workspace_id,
    cluster_id,
    dbr_version,
    worker_node_type,
    azure_attributes.availability                    AS availability,
    azure_attributes.first_on_demand                 AS first_on_demand
  FROM system.compute.clusters
  QUALIFY row_number() OVER (PARTITION BY workspace_id, cluster_id
                             ORDER BY change_time DESC) = 1
),
job_names AS (
  SELECT workspace_id, job_id, name AS job_name
  FROM system.lakeflow.jobs
  QUALIFY row_number() OVER (PARTITION BY workspace_id, job_id
                             ORDER BY change_time DESC) = 1
),
per_job AS (
  SELECT
    up.workspace_id,
    up.job_id,
    count(DISTINCT up.cluster_id)                    AS clusters_used,
    sum(up.cost_usd)                                 AS cost_usd,
    sum(CASE WHEN cc.availability LIKE 'SPOT%'
             THEN up.cost_usd ELSE 0 END)            AS spot_cost_usd,
    sum(CASE WHEN up.is_photon
             THEN up.cost_usd ELSE 0 END)            AS photon_cost_usd,
    min(cc.dbr_version)                              AS oldest_dbr,
    max(cc.worker_node_type)                         AS worker_node_type
  FROM usage_priced up
  LEFT JOIN cluster_config cc
    ON  up.workspace_id = cc.workspace_id
    AND up.cluster_id   = cc.cluster_id
  GROUP BY up.workspace_id, up.job_id
)
SELECT
  pj.workspace_id,
  pj.job_id,
  jn.job_name,
  pj.clusters_used,                                  -- roughly the runs
  pj.worker_node_type,
  pj.oldest_dbr,
  round(pj.cost_usd, 0)                              AS cost_30d_usd,
  round(pj.cost_usd * 365 / 30, 0)                   AS annualized_usd,
  round(100 * pj.spot_cost_usd   / pj.cost_usd, 0)   AS pct_cost_on_spot,
  round(100 * pj.photon_cost_usd / pj.cost_usd, 0)   AS pct_cost_photon,
  CASE
    WHEN pj.cost_usd >= 100 AND pj.spot_cost_usd < 0.1 * pj.cost_usd
      THEN 'workers on demand: try SPOT_WITH_FALLBACK_AZURE, first_on_demand = 1'
    WHEN pj.photon_cost_usd > 0.9 * pj.cost_usd AND pj.cost_usd >= 100
      THEN 'Photon on: check the run got at least 2x faster, else turn it off'
    WHEN try_cast(regexp_extract(pj.oldest_dbr, '^([0-9]+)', 1) AS INT) < 13
      THEN 'runtime older than 13.x: upgrade (speed, support)'
    ELSE ''
  END                                                AS flag
FROM per_job pj
LEFT JOIN job_names jn
  ON  pj.workspace_id = jn.workspace_id
  AND pj.job_id       = jn.job_id
ORDER BY pj.cost_usd DESC
LIMIT 50;

-- How to read it:
--  * spot workers with fallback to on-demand (first_on_demand = 1 keeps
--    the driver on demand) cut the VM part of a batch job: Azure spot
--    prices are often far below on-demand, depending on VM size and
--    region (check the Azure pricing page for yours); keep on-demand for jobs with a hard deadline that cannot
--    absorb a node eviction and retry;
--  * Photon bills more DBUs per hour than the same cluster without it: it pays
--    off only when the run is at least twice as fast, which is common
--    for large SQL and Delta MERGE work and rare for Python UDFs or small
--    tables. Compare two runs before and after;
--  * pct_cost_on_spot is 0 when the cluster configuration rows are
--    missing (clusters older than the compute system tables): check the
--    job settings directly in that case.
