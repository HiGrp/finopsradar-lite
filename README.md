# finopsradar-lite

Free, read-only SQL checks that find the 3 most common Databricks cost leaks in a few minutes, from your own system tables.

*Version française plus bas.*

## What it checks (last 30 days, list prices)

| Check | Why it costs money |
|---|---|
| Spend by product | See where the bill actually goes: jobs, SQL, all-purpose, serverless, model serving... |
| Scheduled jobs on all-purpose clusters | All-purpose compute costs much more per DBU than jobs compute. On Azure Premium (France Central list prices), All-Purpose is 0.5013 €/DBU vs 0.2735 €/DBU for Jobs. Billing records carry no job_id for these runs, so the check matches job task runs to clusters through `system.lakeflow.job_task_run_timeline`. |
| Interactive clusters with no auto-termination (or more than 60 min) | Clusters keep billing after people go home. |
| SQL warehouses with auto-stop over 10 minutes | Every idle period between queries is billed. |

Each check returns the cost over 30 days and an estimated saving, with the assumption written next to the query. The estimates are deliberately cautious.

## Run it

1. Unity Catalog with the `system.billing`, `system.compute` and `system.lakeflow` schemas enabled, and `SELECT` on them.
2. Open a SQL editor or a SQL notebook on any SQL warehouse.
3. Paste [`sql/top3-waste-en.sql`](sql/top3-waste-en.sql) (or the French version [`sql/top3-gaspillages-fr.sql`](sql/top3-gaspillages-fr.sql)) and run all.

Read only: it queries billing, configuration and job run metadata, never your business data, and writes nothing (one temporary view, dropped with your session).

Amounts are in USD at list price, before any negotiated discount, so your real bill may be lower.

## More queries

| File | What it gives you |
|---|---|
| [`sql/all-purpose-clusters-cost.sql`](sql/all-purpose-clusters-cost.sql) | Each interactive (all-purpose) cluster that billed in the last 30 days, with its owner, size, auto-termination, billed hours and the share of its cost between 20h and 7h UTC. A flag points at the setting to fix first: no auto-termination, a long timeout, or night work that belongs on a job cluster. |
| [`sql/top-jobs-cost.sql`](sql/top-jobs-cost.sql) | The 20 most expensive jobs over 30 days, with their name, annualized cost, share of job spend and SKUs used. A quick way to pick which jobs to tune first. |
| [`sql/job-clusters-spot-photon.sql`](sql/job-clusters-spot-photon.sql) | For each job on classic jobs compute, its 30-day cost, the share billed on clusters with Azure spot workers, the share billed with Photon and the oldest runtime used. Flags jobs whose workers all run on demand, Photon left on without checking the speed-up, and runtimes older than 13.x. |
| [`sql/failed-job-runs-cost.sql`](sql/failed-job-runs-cost.sql) | For each job, how many runs failed, timed out or were cancelled over 30 days, what those runs cost and their share of the job's spend, with the termination codes. Retries on a recurring error pay the same hours several times. |
| [`sql/lakeflow-pipelines-cost.sql`](sql/lakeflow-pipelines-cost.sql) | Each Lakeflow Declarative Pipeline (DLT) that billed in the last 30 days, with its edition (Core, Pro, Advanced), classic or serverless, hours billed out of 720 and the last 7 days against the 7 before. Flags pipelines left in continuous mode, Advanced edition where Pro or Core would do, and sudden cost jumps. |
| [`sql/daily-spend-spikes.sql`](sql/daily-spend-spikes.sql) | Days in the last 45 where a workspace and product spent at least 1.5 times its average of the 7 previous days. Catches a cluster left running or a raised auto-stop before the monthly bill does. |
| [`sql/sql-warehouse-cost.sql`](sql/sql-warehouse-cost.sql) | Each SQL warehouse that billed in the last 30 days, with its type, size, scaling range, auto-stop and annualized cost, plus a flag on the setting to look at first (auto-stop disabled or too long, min clusters above 1, classic type). |
| [`sql/serving-endpoints-cost.sql`](sql/serving-endpoints-cost.sql) | Each model serving endpoint that billed in the last 30 days, with its cost, the trend of the last 7 days and how many of the 720 hours it billed. Endpoints that bill around the clock are flagged: often scale-to-zero turned off after a demo or a POC. |
| [`sql/serverless-cost.sql`](sql/serverless-cost.sql) | The 50 serverless jobs, notebooks and pipelines that cost the most over 30 days, with who runs them and the last 7 days against the 7 before. Flags a job whose spend doubled and a notebook that bills most days and should become a scheduled job. |
| [`sql/untagged-spend.sql`](sql/untagged-spend.sql) | Share of spend per product (jobs, SQL, all-purpose, serverless...) that carries no chargeback tag, such as `cost_center`. Untagged spend is the part nobody owns, so nobody cuts it. |

## Open data: Azure Databricks prices in EUR

[`data/`](data/) holds every Azure Databricks list price in euros for 53 Azure regions (CSV and JSON, CC BY 4.0), from the Azure Retail Prices API. See [data/README.md](data/README.md).

## Going further

These 3 checks are a small part of what usually drives a Databricks bill (VM sizing, spot, Photon, model serving endpoints, storage that is never vacuumed, NAT traffic...).

Free tools (in French):

- [Databricks on Azure cost simulator](https://finopsradar.com/outils/simulateur-cout-databricks-azure.html)
- [Azure Databricks bill analyzer](https://finopsradar.com/outils/analyseur-facture-azure-databricks.html): drop a Cost Management CSV export; it never leaves your browser
- [Azure Databricks DBU prices by region](https://finopsradar.com/prix/)

For a full review (100+ rules, Azure bill included, 5 days, read only, fixed price and guaranteed: not billed if it finds less than €10,000 of yearly savings), see [FinOps Radar](https://finopsradar.com/).

---

## En français

Des requêtes SQL gratuites, en lecture seule, qui trouvent en quelques minutes les 3 gaspillages Databricks les plus fréquents à partir de vos tables système :

- les jobs planifiés qui tournent sur des clusters all-purpose (le DBU all-purpose coûte nettement plus cher que le DBU Jobs) ;
- les clusters interactifs sans arrêt automatique, ou avec un délai de plus d'une heure ;
- les SQL warehouses dont l'arrêt automatique dépasse 10 minutes.

Lancez [`sql/top3-gaspillages-fr.sql`](sql/top3-gaspillages-fr.sql) dans un SQL warehouse. Les montants sont au prix catalogue (USD) sur 30 jours, et chaque économie est une estimation prudente dont l'hypothèse est écrite à côté de la requête.

Guide détaillé : [Tables système Databricks : le coût de chaque cluster, job et warehouse](https://finopsradar.com/ressources/tables-systeme-databricks-cout-cluster-job-warehouse.html).

Diagnostic complet en 5 jours, à prix fixe et garanti : s'il trouve moins de 10 000 € d'économies par an, il n'est pas facturé. Détails : [finopsradar.com](https://finopsradar.com/).

## License

MIT. Issues and pull requests welcome: if a query fails on your workspace, open an issue with the error message.
