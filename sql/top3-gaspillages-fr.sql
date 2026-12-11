-- =====================================================================
--  FinOpsRadar — Top 3 des gaspillages Databricks (version gratuite)
--  https://finopsradar.com
--
--  Ce script est 100 % en LECTURE SEULE : il ne lit que les tables
--  système de facturation, de configuration et d'historique des jobs
--  (system.billing.*, system.compute.*, system.lakeflow.*). Il ne lit
--  aucune de vos données métier et
--  n'écrit rien.
--
--  Prérequis : Unity Catalog activé, tables système "billing",
--  "compute" et "lakeflow" activées, droit SELECT sur ces schémas.
--  À exécuter dans un SQL Warehouse ou un notebook SQL.
--
--  Les montants sont calculés au PRIX CATALOGUE (USD, avant remise
--  négociée) sur les 30 derniers jours. Les économies sont des
--  ESTIMATIONS basées sur des hypothèses prudentes, indiquées dans
--  chaque requête.
--
--  Pour aller plus loin (100+ règles, facture Azure, plan d'action
--  chiffré) : https://calendly.com/higroup/finops-radar
-- =====================================================================


-- ---------------------------------------------------------------------
-- 0. Coût par ligne de consommation (30 derniers jours, prix catalogue)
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
-- 1. Jobs planifiés qui tournent sur des clusters "all-purpose"
--    Les clusters all-purpose (interactifs) coûtent nettement plus cher
--    par DBU que le "jobs compute" (environ 45 % de moins en Jobs au
--    prix catalogue Azure Premium).
--    La facturation ne porte pas de job_id quand un job tourne sur un
--    cluster all-purpose : les exécutions sont donc rapprochées des
--    clusters via system.lakeflow.job_task_run_timeline.
--    cout_jobs_30j_usd = coût du cluster x part de ses heures actives
--    avec un job en cours (approximation : un cluster partagé ne se
--    découpe pas exactement). Hypothèse d'économie : 40 % de cette part
--    en basculant ces jobs sur des job clusters.
-- ---------------------------------------------------------------------
WITH ap_clusters AS (
  -- clusters all-purpose (créés depuis l'interface ou l'API)
  SELECT workspace_id, cluster_id
  FROM system.compute.clusters
  WHERE cluster_source IN ('UI', 'API')
  QUALIFY row_number() OVER (PARTITION BY workspace_id, cluster_id ORDER BY change_time DESC) = 1
),
task_runs AS (
  -- exécutions de tâches de jobs des 30 derniers jours sur ces clusters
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
  'Jobs sur clusters all-purpose'                   AS gaspillage,
  (SELECT count(DISTINCT workspace_id, job_id) FROM task_runs) AS nb_jobs_concernes,
  count(*)                                          AS nb_clusters,
  round(sum(a.cost_usd), 0)                         AS cout_clusters_30j_usd,
  round(sum(a.cost_usd * least(1, j.job_hours / a.active_hours)), 0)             AS cout_jobs_30j_usd,
  round(sum(a.cost_usd * least(1, j.job_hours / a.active_hours)) * 0.40, 0)      AS economie_estimee_30j_usd,
  round(sum(a.cost_usd * least(1, j.job_hours / a.active_hours)) * 0.40 * 12, 0) AS economie_estimee_an_usd
FROM job_hours j
JOIN ap_cost a ON a.workspace_id = j.workspace_id AND a.cluster_id = j.cluster_id;


-- ---------------------------------------------------------------------
-- 2. Clusters interactifs sans arrêt automatique (ou > 60 min)
--    Un cluster qui reste allumé après usage facture pour rien.
--    Hypothèse d'économie : 20 % du coût de ces clusters en passant
--    l'arrêt automatique à 20-30 minutes.
-- ---------------------------------------------------------------------
WITH clusters_actuels AS (
  SELECT *
  FROM system.compute.clusters
  QUALIFY row_number() OVER (PARTITION BY cluster_id ORDER BY change_time DESC) = 1
)
SELECT
  'Clusters sans arrêt automatique (ou > 60 min)' AS gaspillage,
  count(DISTINCT c.cluster_id)            AS nb_clusters_concernes,
  round(sum(u.cost_usd), 0)               AS cout_30j_usd,
  round(sum(u.cost_usd) * 0.20, 0)        AS economie_estimee_30j_usd,
  round(sum(u.cost_usd) * 0.20 * 12, 0)   AS economie_estimee_an_usd
FROM clusters_actuels c
JOIN frr_usage_cost u ON u.cluster_id = c.cluster_id
WHERE c.delete_time IS NULL
  AND c.cluster_source IN ('UI', 'API')
  AND (c.auto_termination_minutes IS NULL
       OR c.auto_termination_minutes = 0
       OR c.auto_termination_minutes > 60);


-- ---------------------------------------------------------------------
-- 3. SQL Warehouses avec arrêt automatique trop long (> 10 min)
--    Un warehouse qui attend 30-60 min avant de s'arrêter facture
--    chaque période d'inactivité. Hypothèse d'économie : 15 % du coût
--    de ces warehouses en passant l'auto-stop à 5-10 minutes.
-- ---------------------------------------------------------------------
WITH warehouses_actuels AS (
  SELECT *
  FROM system.compute.warehouses
  QUALIFY row_number() OVER (PARTITION BY warehouse_id ORDER BY change_time DESC) = 1
)
SELECT
  'SQL Warehouses avec auto-stop > 10 min' AS gaspillage,
  count(DISTINCT w.warehouse_id)          AS nb_warehouses_concernes,
  round(sum(u.cost_usd), 0)               AS cout_30j_usd,
  round(sum(u.cost_usd) * 0.15, 0)        AS economie_estimee_30j_usd,
  round(sum(u.cost_usd) * 0.15 * 12, 0)   AS economie_estimee_an_usd
FROM warehouses_actuels w
JOIN frr_usage_cost u ON u.warehouse_id = w.warehouse_id
WHERE w.delete_time IS NULL
  AND (w.auto_stop_minutes IS NULL
       OR w.auto_stop_minutes = 0
       OR w.auto_stop_minutes > 10);


-- ---------------------------------------------------------------------
-- Pour situer : dépense totale Databricks des 30 derniers jours
-- ---------------------------------------------------------------------
SELECT round(sum(cost_usd), 0) AS depense_totale_30j_usd_prix_catalogue
FROM frr_usage_cost;

-- =====================================================================
--  Ces 3 contrôles ne représentent qu'une petite partie des gaspillages
--  habituels (dimensionnement des VM Azure, endpoints de serving,
--  stockage non purgé, Photon, spot, etc.).
--  Diagnostic complet en 5 jours, à prix fixe et garanti : non facturé
--  s'il trouve moins de 10 000 €/an d'économies.
--  https://calendly.com/higroup/finops-radar
-- =====================================================================
