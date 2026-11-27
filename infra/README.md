# Azure deployment

OneBusAway for the MBTA on Azure Container Apps, with a private PostgreSQL
database and Application Insights. Everything is described in one Bicep
template and deployed as a single Azure deployment; nothing is created by hand.

**Status: deployed on 2026-11-27** to resource group `rg-oba-mbta` in
`centralus`. These resources are billed (about $4.40 a day) until the group is
deleted.

## Files

| File | What it does | Checked how |
| --- | --- | --- |
| `main.bicep` | Network, database, registry, monitoring, Container Apps environment, budget alert. | Deployed. |
| `modules/app.bicep` | The API server, the daily feed check, the availability test and the alerts. | Deployed. The telemetry setting in it was applied to the running server by hand and has not yet gone through a template deployment. |
| `image/Dockerfile` | Server image with the schedule bundle and the Application Insights agent built in. | Built, pushed and running. |
| `scripts/Build-BundleImage.ps1` | Downloads the feed and builds that image. Pushes nothing. | Run as part of the deployment. |
| `scripts/Deploy.ps1` | Runs the deployment in order. `-WhatIf` creates nothing. | Run for real. Its retry of the first step was added after the run and has not itself been exercised. |
| `scripts/Update-Bundle.ps1` | Builds an image from the newest feed and switches the server to it. | Never run. |
| `scripts/feed-check.sh` | Prints the status line that the schedule alert reads. Runs daily in Azure. | Ran in Azure inside the server image and logged its line. |
| `scripts/Common.ps1` | Helpers shared by the scripts. | Used by the deployment. |
## See what would be created

```powershell
.\infra\scripts\Deploy.ps1 -AlertEmail you@example.com -WhatIf
```

## Deploy

Needs the Azure CLI signed in (`az login`) and Docker Desktop running.

```powershell
.\infra\scripts\Deploy.ps1 -AlertEmail you@example.com
```

It prints the server address and a link that adds the server to the
OneBusAway phone app. The region defaults to `centralus`; this subscription
cannot create the database in `eastus` or `eastus2`.

## When the MBTA publishes a new schedule

The "schedule needs attention" alert emails you. Then, with Docker Desktop
running:

```powershell
.\infra\scripts\Update-Bundle.ps1
```

## Stop paying

Delete the resource group. This removes everything, including the database:

```powershell
az group delete --name rg-oba-mbta
```

## What the first deployment showed

- The private DNS link can fail once with "virtual network not found" right
  after the network is created. `Deploy.ps1` now retries that step.
- The availability test starts before the server's first start-up has
  finished, so one false "not answering" email at first deployment is expected.
- The Application Insights agent, left alone, records every database query:
  1.5 to 2 GB a day. `modules/app.bicep` turns that off.
- Requests are sampled at `telemetrySamplingPercentage` (default 10). Count
  them in queries with `sum(ItemCount)`, not `count()`.
- Azure also creates things the template does not list: a load balancer and
  one public address in a managed `ME_...` group (billed, removed with the
  environment), an Application Insights "Failure Anomalies" rule with its
  action group (free), and a `NetworkWatcherRG` group (free, and not removed
  when `rg-oba-mbta` is deleted).
- The agent does record the server's downloads from `cdn.mbta.com`, so
  `enableRealtimeFetchAlert` can be set to `true`. It adds a second log alert,
  about $0.50 a month.

## Running Deploy.ps1 again

It is safe to rerun. Each run generates a new database password and updates
both the database and the server with it. The budget's start date is the first
of the current month; if a rerun in a later month is refused for that reason,
pass `-BudgetAmount 0`, which leaves the existing budget alone. This has not
been tried.
## Secrets

None are stored here. `Deploy.ps1` generates the database password in memory
and passes it to Azure through a temporary parameter file that it deletes. The
password then exists in two places: the PostgreSQL server (administrator
`oba_admin`) and the container app's secret `jdbc-password`. To change it, run
`Deploy.ps1` again.
