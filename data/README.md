# Azure Databricks list prices in EUR, all regions

Every Azure Databricks meter (DBU per compute type, DSU, Clean Rooms, replication, private network gateway...) for 53 Azure regions, Standard and Premium tiers, in euros.

- **Source:** [Azure Retail Prices API](https://learn.microsoft.com/rest/api/cost-management/retail-prices/azure-retail-prices) (`prices.azure.com`, `currencyCode='EUR'`, service "Azure Databricks").
- **Snapshot:** 7 December 2026.
- **Scope:** public list prices before any discount or commitment (DBCU). Free-trial and non-billable POC meters are removed. Virtual machines, disks and network are billed separately by Azure and are not included.
- **Standard tier:** kept for history. Microsoft retired it: new workspaces must be Premium since 1 April 2026, and remaining Standard workspaces are upgraded to Premium through a phased rollout starting 1 October 2026 ([Microsoft Learn](https://learn.microsoft.com/azure/databricks/admin/account-settings/standard-tier)).

## Files

| File | Content |
|---|---|
| `azure-databricks-prices-eur.csv` | One row per region, SKU and unit |
| `azure-databricks-prices-eur.json` | Same rows, plus source and snapshot metadata |

Columns: `region` (Azure region name), `location` (display name), `tier` (Standard or Premium), `sku`, `meter`, `unit` (`1 Hour` = per DBU-hour), `price_eur`, `effective_date`.

## Example: DBU price for jobs compute in France Central

```bash
grep '^francecentral,.*,Premium Jobs Compute,' azure-databricks-prices-eur.csv
```

A readable comparison of the 12 European regions is on [finopsradar.com](https://finopsradar.com/en/prices/europe-comparison.html) ([version française](https://finopsradar.com/prix/comparatif-europe.html)).

## Licence

The data in this folder is published under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/): reuse it freely, with credit to "FinOps Radar (finopsradar.com)". Prices belong to Microsoft's public price list; always check the [Azure pricing page](https://azure.microsoft.com/pricing/details/databricks/) before a purchase decision.
