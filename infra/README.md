# Azure deployment

OneBusAway for the MBTA on Azure Container Apps, with a private PostgreSQL
database and Application Insights. Everything is described in one Bicep
template and deployed as a single Azure deployment; nothing is created by hand.

**Status on 2026-11-27: nothing has been deployed.** The template compiles and
Azure's what-if check accepts it. Deploying for real creates billed resources.

## Files

| File | What it does | Checked how |
| --- | --- | --- |
| `main.bicep` | Network, database, registry, monitoring, Container Apps environment, budget alert. | Compiles; what-if against the subscription lists 22 resources to create and no errors. Never deployed. |
| `modules/app.bicep` | The API server, the daily feed check, the availability test and the alerts. | Same. |
| `image/Dockerfile` | Server image with the schedule bundle and the Application Insights agent built in. | Built on this PC; the image started and served against PostgreSQL 16 with TLS required. |
| `scripts/Build-BundleImage.ps1` | Downloads the feed and builds that image. Pushes nothing. | Run on this PC. |
| `scripts/Deploy.ps1` | Runs the deployment in order. `-WhatIf` creates nothing. | `-WhatIf` run; the real path has never run. |
| `scripts/Update-Bundle.ps1` | Builds an image from the newest feed and switches the server to it. | Parses; never run. |
| `scripts/feed-check.sh` | Prints the status line that the schedule alert reads. Runs daily in Azure. | Run in Git Bash on this PC. Not yet run inside the server image. |
| `scripts/Common.ps1` | Helpers shared by the scripts. | Parses; the password and parameter-file helpers were run. |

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

## Things to check on the first real deployment

- The database accepts the server's connections and the server creates its
  tables (it did against a local PostgreSQL 16).
- `feed-check.sh` prints its status line inside the server image, which uses
  `wget` where the local test used `curl`.
- The memory alert threshold (90% of 2 GiB). Locally the container's total
  including file cache reached 1.92 GiB while the server itself used 1.34 GiB,
  so the threshold may need raising if it fires at rest.
- Whether the Application Insights agent records the server's downloads from
  `cdn.mbta.com`. If it does, set `enableRealtimeFetchAlert` to `true`.

## Secrets

None are stored here. `Deploy.ps1` generates the database password in memory
and passes it to Azure through a temporary parameter file that it deletes. To
change the password, run `Deploy.ps1` again.
