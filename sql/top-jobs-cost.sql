-- =====================================================================
--  finopsradar-lite: the 20 most expensive Databricks jobs (last 30 days)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.* and system.lakeflow.jobs only.
--  Requirements: Unity Catalog, the "billing" and "lakeflow" system
--  schemas enabled, SELECT on them. Run in a SQL warehouse.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount).
--  Only usage that carries a job_id is counted: jobs compute and
--  serverless jobs. Job runs on all-purpose clusters carry no job_id in
--  billing records; use check 1 of top3-waste-en.sql for those.
-- =====================================================================

WITH job_cost AS (
  SELECT
    u.workspace_id,
    u.usage_metadata.job_id AS job_id,
    u.sku_name,
    u.usage_quantity * p.pricing.default AS cost_usd
  FROM system.billing.usage u
  JOIN system.billing.list_prices p
    ON  u.sku_name   = p.sku_name
    AND u.cloud      = p.cloud
    AND u.usage_unit = p.usage_unit
    AND u.usage_end_time >= p.price_start_time
    AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
  WHERE u.usage_date >= date_sub(current_date(), 30)
    AND u.usage_metadata.job_id IS NOT NULL
),
latest_job AS (
  -- system.lakeflow.jobs is a slowly changing table: keep the latest row
  SELECT workspace_id, job_id, name
  FROM system.lakeflow.jobs
  QUALIFY row_number() OVER (PARTITION BY workspace_id, job_id
                             ORDER BY change_time DESC) = 1
)
SELECT
  c.workspace_id,
  c.job_id,
  j.name                                     AS job_name,
  round(sum(c.cost_usd), 0)                  AS cost_30d_usd,
  round(sum(c.cost_usd) * 365 / 30, 0)       AS annualized_usd,
  round(100 * sum(c.cost_usd) / sum(sum(c.cost_usd)) OVER (), 1) AS pct_of_job_spend,
  array_join(array_sort(collect_set(c.sku_name)), ', ') AS skus
FROM job_cost c
LEFT JOIN latest_job j
  ON j.workspace_id = c.workspace_id AND j.job_id = c.job_id
GROUP BY c.workspace_id, c.job_id, j.name
ORDER BY cost_30d_usd DESC
LIMIT 20;

-- What to look at first in the result:
--  * a job with an "ALL_PURPOSE" SKU next to "JOBS": part of its tasks run
--    on an interactive cluster (see top3-waste-en.sql, check 1);
--  * a small job with a large cost: check cluster size, Photon (it
--    raises the DBU rate and is not always worth it) and the schedule;
--  * a job with no name: it was deleted, but it was still billed.
