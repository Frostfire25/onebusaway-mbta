# Azure deployment files

OneBusAway for the MBTA on Azure Container Apps, with a private PostgreSQL
database and Application Insights. The full plan, costs and open decisions are
in the session's hosting plan; this file says what is here and what is not.

**Status: work in progress, paused on 2026-11-27. Nothing here has been
deployed, and `main.bicep` has never been compiled.**

## What is here

| File | State |
| --- | --- |
| `image/Dockerfile` | **Tested locally.** Builds the server image with the schedule bundle and the Application Insights agent baked in. The resulting image started and served against PostgreSQL 16 with TLS required. |
| `scripts/Build-BundleImage.ps1` | **Tested locally.** Downloads the feed, reads its dates and builds the image. Pushes nothing. |
| `scripts/feed-check.sh` | **Tested in Git Bash only** (the `curl` path). The `wget` path, which the server image would use, is untested. |
| `main.bicep` | **Untested and incomplete.** Written but never compiled or run through what-if. It references `modules/app.bicep`, which does not exist yet, so it will not compile as it stands. |

## What is missing

1. `modules/app.bicep`, taking the parameters `main.bicep` passes to it:
   - The container app: 1 vCPU / 2 Gi, exactly one replica, single revision
     mode, external ingress on port 8080, image pulled from the registry with
     the app's managed identity.
   - Its environment: `TZ=America/New_York`, `CATALINA_OPTS=-Xmx1280m`,
     `JDBC_URL` (PostgreSQL, `sslmode=require`), `JDBC_DRIVER=org.postgresql.Driver`,
     `JDBC_USER`, `JDBC_PASSWORD` from a secret, `GTFS_RT_FEEDS` as in the local
     Compose file, `JAVA_TOOL_OPTIONS=-javaagent:/opt/appinsights/applicationinsights-agent.jar`,
     `APPLICATIONINSIGHTS_CONNECTION_STRING` from a secret,
     `APPLICATIONINSIGHTS_ROLE_NAME=oba-api`, `FEED_LAST_MODIFIED`, `FEED_END_DATE`.
   - Probes on `/api/where/agencies-with-coverage.json?key=org.onebusaway.iphone`
     (startup and readiness) and TCP 8080 (liveness). The server took 141 s to
     answer on 1 CPU locally; allow several times that.
   - The daily job that runs `scripts/feed-check.sh` in the same image.
   - The availability test, its alert, and the restart, memory, database-health
     and feed-status alerts.
2. `scripts/Deploy.ps1`: generate the database password, deploy `main.bicep`
   without an image, restart the database once so `max_connections` applies,
   build and push the image, then deploy again with the image.
3. `scripts/Update-Bundle.ps1`: when the MBTA publishes a new feed, build and
   push a new image and point the app and the job at it.

## First thing to do on resuming

Confirm the region with the user (`centralus` is provisional), then write
`modules/app.bicep`, compile with `az bicep build --file infra/main.bicep`, and
run what-if against the resource group before creating anything:

```powershell
az deployment group what-if --resource-group rg-oba-mbta --template-file infra/main.bicep `
  --parameters alertEmail=<address> dbAdminPassword=<throwaway> apiImage=oba-mbta-api:placeholder
```

What-if creates nothing. Everything after it costs money and needs the user's
go-ahead.
