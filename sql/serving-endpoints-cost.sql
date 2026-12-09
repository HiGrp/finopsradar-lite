-- =====================================================================
--  finopsradar-lite: cost of each model serving endpoint, and how many
--  hours it billed (last 30 days, list prices)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage and system.billing.list_prices.
--  Requirements: Unity Catalog, the "billing" system schema enabled,
--  SELECT on it. Run in a SQL warehouse.
--
--  One row per serving endpoint that billed in the last 30 days: 30-day
--  cost, annualized cost, number of hours with billing out of 720, and the
--  cost of the last 7 days to see the trend.
--  An endpoint that bills almost every hour either has steady traffic or
--  has scale-to-zero turned off: the "flag" column points at the second
--  case, which is the usual forgotten endpoint after a demo or a POC.
--
--  Amounts use LIST PRICES (USD, before any negotiated discount).
-- =====================================================================

WITH usage_priced AS (
  SELECT
    u.workspace_id,
    u.usage_metadata.endpoint_id                     AS endpoint_id,
    u.usage_metadata.endpoint_name                   AS endpoint_name,
    u.sku_name,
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
    AND u.billing_origin_product = 'MODEL_SERVING'
    AND u.usage_quantity > 0
),
per_endpoint AS (
  SELECT
    workspace_id,
    endpoint_id,
    max(endpoint_name)                               AS endpoint_name,
    array_join(array_sort(collect_set(sku_name)), ', ') AS skus,
    count(DISTINCT date_trunc('HOUR', usage_start_time)) AS billed_hours,
    count(DISTINCT usage_date)                       AS billed_days,
    sum(cost_usd)                                    AS cost_usd,
    sum(CASE WHEN usage_date >= date_sub(current_date(), 7)
             THEN cost_usd ELSE 0 END)               AS cost_7d_usd,
    max(usage_start_time)                            AS last_billed
  FROM usage_priced
  GROUP BY workspace_id, endpoint_id
)
SELECT
  workspace_id,
  endpoint_id,
  endpoint_name,
  skus,
  billed_days,
  billed_hours,                                     -- out of 720
  round(100 * billed_hours / 720, 0)                AS pct_hours_billed,
  round(cost_usd, 0)                                AS cost_30d_usd,
  round(cost_7d_usd, 0)                             AS cost_7d_usd,
  round(cost_usd * 365 / 30, 0)                     AS annualized_usd,
  last_billed,
  CASE
    WHEN billed_hours >= 650                        THEN 'bills ~24/7: check scale-to-zero and traffic'
    WHEN billed_hours >= 360                        THEN 'bills over half the time: check traffic'
    WHEN last_billed < current_timestamp() - INTERVAL 7 DAYS
                                                    THEN 'no billing for 7 days: delete if unused'
    ELSE ''
  END                                               AS flag
FROM per_endpoint
ORDER BY cost_usd DESC
LIMIT 50;

-- How to read it:
--  * scale-to-zero is off by default on many endpoints created from
--    notebooks or the UI; a CPU or GPU endpoint that keeps one replica up
--    bills every hour, with or without requests;
--  * if the endpoint has steady traffic, the row is fine: look at the
--    workload size (and GPU type) instead, and at provisioned throughput
--    sized above the real token rate;
--  * pay-per-token foundation model endpoints bill per request, so they
--    show few billed hours unless they are used all day;
--  * endpoint_name is empty for some SKUs on older billing records: use
--    endpoint_id with the Serving page or system.serving.served_entities.
