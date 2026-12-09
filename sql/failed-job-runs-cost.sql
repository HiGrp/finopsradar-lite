-- =====================================================================
--  finopsradar-lite: what failed, timed-out and cancelled job runs cost
--  (last 30 days, list prices)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage, system.billing.list_prices,
--  system.lakeflow.job_run_timeline and system.lakeflow.jobs.
--  Requirements: Unity Catalog, the "billing" and "lakeflow" system
--  schemas enabled, SELECT on them. Run in a SQL warehouse.
--
--  One row per job: number of runs, how many did not succeed, the cost of
--  those runs and their share of the job's cost. A run that fails after
--  two hours and is retried pays the two hours twice.
--
--  Billing records carry job_run_id for job clusters and serverless jobs.
--  Runs on all-purpose clusters have no job_run_id in billing and are not
--  counted here (see top3-waste-en.sql for those).
--
--  Amounts use LIST PRICES (USD, before any negotiated discount) and cover
--  the Databricks DBU part only: on classic compute the Azure VMs come on
--  top, on your Azure invoice.
-- =====================================================================

WITH run_cost AS (
  SELECT
    u.workspace_id,
    u.usage_metadata.job_id                          AS job_id,
    u.usage_metadata.job_run_id                      AS run_id,
    sum(u.usage_quantity * p.pricing.default)        AS cost_usd
  FROM system.billing.usage u
  JOIN system.billing.list_prices p
    ON  u.sku_name   = p.sku_name
    AND u.cloud      = p.cloud
    AND u.usage_unit = p.usage_unit
    AND u.usage_end_time >= p.price_start_time
    AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
  WHERE u.usage_date >= date_sub(current_date(), 30)
    AND u.usage_metadata.job_run_id IS NOT NULL
    AND u.usage_quantity > 0
  GROUP BY 1, 2, 3
),
run_result AS (
  -- job_run_timeline cuts long runs into several rows; the result_state
  -- is set on the last one only.
  SELECT workspace_id, job_id, run_id,
         max(result_state)                           AS result_state,
         max(termination_code)                       AS termination_code
  FROM system.lakeflow.job_run_timeline
  WHERE period_start_time >= date_sub(current_date(), 32)
    AND result_state IS NOT NULL
  GROUP BY 1, 2, 3
),
job_names AS (
  SELECT workspace_id, job_id, name, creator_id
  FROM system.lakeflow.jobs
  QUALIFY row_number() OVER (PARTITION BY workspace_id, job_id
                             ORDER BY change_time DESC) = 1
),
per_job AS (
  SELECT
    rc.workspace_id,
    rc.job_id,
    count(*)                                         AS runs,
    count_if(rr.result_state <> 'SUCCEEDED')         AS runs_not_succeeded,
    sum(rc.cost_usd)                                 AS cost_usd,
    sum(CASE WHEN rr.result_state <> 'SUCCEEDED'
             THEN rc.cost_usd ELSE 0 END)            AS failed_cost_usd,
    concat_ws(', ', collect_set(
      CASE WHEN rr.result_state <> 'SUCCEEDED'
           THEN coalesce(rr.termination_code, rr.result_state) END))
                                                     AS failure_reasons
  FROM run_cost rc
  LEFT JOIN run_result rr
    ON  rc.workspace_id = rr.workspace_id
    AND rc.job_id       = rr.job_id
    AND rc.run_id       = rr.run_id
  GROUP BY 1, 2
)
SELECT
  pj.workspace_id,
  pj.job_id,
  j.name                                             AS job_name,
  j.creator_id,
  pj.runs,
  pj.runs_not_succeeded,
  round(pj.cost_usd, 0)                              AS cost_30d_usd,
  round(pj.failed_cost_usd, 0)                       AS failed_runs_cost_usd,
  round(100 * pj.failed_cost_usd / pj.cost_usd, 0)   AS pct_cost_failed,
  round(pj.failed_cost_usd * 365 / 30, 0)            AS failed_annualized_usd,
  pj.failure_reasons
FROM per_job pj
LEFT JOIN job_names j
  ON  pj.workspace_id = j.workspace_id
  AND pj.job_id       = j.job_id
WHERE pj.failed_cost_usd > 0
ORDER BY pj.failed_cost_usd DESC
LIMIT 50;

-- How to read it:
--  * a high pct_cost_failed with many runs usually means retries on a
--    recurring error (schema change, missing file, quota): fix the cause,
--    or cap retries and add a cheap check task before the heavy one;
--  * TIMED_OUT or CANCELLED runs that cost a lot often hide a cluster
--    that is too small, or a job stuck waiting on a lock or an API;
--  * runs still in progress have no result_state yet and are left out.
