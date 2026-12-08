-- =====================================================================
--  finopsradar-lite: Databricks spend with no cost-allocation tag
--  (last 30 days)
--  https://github.com/HiGrp/finopsradar-lite
--
--  READ ONLY. Reads system.billing.usage and system.billing.list_prices.
--  Requirements: Unity Catalog, the "billing" system schema enabled,
--  SELECT on it. Run in a SQL warehouse.
--
--  Change the tag key below ('cost_center') to the one your company uses
--  for chargeback (team, project, owner...). Matching is case sensitive.
--
--  custom_tags holds cluster tags, job tags, SQL warehouse tags and
--  serverless budget policy tags. Amounts use LIST PRICES (USD, before
--  any negotiated discount).
-- =====================================================================

WITH params AS (
  SELECT 'cost_center' AS tag_key        -- <== your chargeback tag key
),
cost AS (
  SELECT
    u.billing_origin_product                         AS product,
    u.usage_quantity * p.pricing.default             AS cost_usd,
    coalesce(u.custom_tags[k.tag_key], '') <> '' AS has_tag,
    size(coalesce(u.custom_tags, map())) > 0         AS has_any_tag
  FROM system.billing.usage u
  CROSS JOIN params k
  JOIN system.billing.list_prices p
    ON  u.sku_name   = p.sku_name
    AND u.cloud      = p.cloud
    AND u.usage_unit = p.usage_unit
    AND u.usage_end_time >= p.price_start_time
    AND (p.price_end_time IS NULL OR u.usage_end_time < p.price_end_time)
  WHERE u.usage_date >= date_sub(current_date(), 30)
)
SELECT
  coalesce(product, 'ALL PRODUCTS')                          AS product,
  round(sum(cost_usd), 0)                                    AS cost_30d_usd,
  round(sum(CASE WHEN NOT has_tag THEN cost_usd END), 0)     AS without_tag_usd,
  round(100 * sum(CASE WHEN NOT has_tag THEN cost_usd END)
            / nullif(sum(cost_usd), 0), 1)                   AS pct_without_tag,
  round(100 * sum(CASE WHEN NOT has_any_tag THEN cost_usd END)
            / nullif(sum(cost_usd), 0), 1)                   AS pct_with_no_tag_at_all
FROM cost
GROUP BY ROLLUP (product)
ORDER BY (product = 'ALL PRODUCTS') DESC, without_tag_usd DESC NULLS LAST;

-- How to read it:
--  * the first row is the whole account: above 10 % without tag, nobody
--    can be held accountable for that part of the bill;
--  * SQL warehouses and all-purpose clusters are tagged in their own
--    settings; jobs on jobs compute inherit the job's tags;
--  * serverless (notebooks, jobs, DLT) has no cluster to tag: attach a
--    serverless budget policy carrying the tag;
--  * some usage cannot be tagged at all (e.g. some networking or storage
--    lines): pct_with_no_tag_at_all helps tell it apart.
