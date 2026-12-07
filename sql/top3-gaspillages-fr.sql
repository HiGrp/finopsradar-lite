-- =====================================================================
--  FinOpsRadar — Top 3 des gaspillages Databricks (version gratuite)
--  https://finopsradar.com
--
--  Ce script est 100 % en LECTURE SEULE : il ne lit que les tables
--  système de facturation et de configuration (system.billing.*,
--  system.compute.*). Il ne lit aucune de vos données métier et
--  n'écrit rien.
--
--  Prérequis : Unity Catalog activé, tables système "billing" et
--  "compute" activées, droit SELECT sur ces schémas.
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
  u.usage_date,
  u.sku_name,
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
--    par DBU que le "jobs compute". Hypothèse d'économie : 40 % du coût
--    en basculant ces jobs sur des job clusters.
-- ---------------------------------------------------------------------
SELECT
  'Jobs sur clusters all-purpose' AS gaspillage,
  count(DISTINCT job_id)          AS nb_jobs_concernes,
  round(sum(cost_usd), 0)         AS cout_30j_usd,
  round(sum(cost_usd) * 0.40, 0)  AS economie_estimee_30j_usd,
  round(sum(cost_usd) * 0.40 * 12, 0) AS economie_estimee_an_usd
FROM frr_usage_cost
WHERE job_id IS NOT NULL
  AND sku_name LIKE '%ALL_PURPOSE%';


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
--  Diagnostic complet en 5 jours, gratuit si nous trouvons moins de
--  10 000 €/an d'économies : https://calendly.com/higroup/finops-radar
-- =====================================================================
