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
| `image/Dockerfile` | Server image with the schedule bundle, the Application Insights agent and a SQL Server driver built in. | Built, pushed and running, except the SQL Server driver, which was added later and tested on this computer only (see "SQL Server"). |
| `scripts/Build-BundleImage.ps1` | Downloads the feed and builds that image. Pushes nothing. | Run as part of the deployment. |
| `scripts/Deploy.ps1` | Runs the deployment in order. `-WhatIf` creates nothing. | Run for real. Its retry of the first step was added after the run and has not itself been exercised. |
| `scripts/Update-Bundle.ps1` | Builds an image from the newest feed and switches the server to it. | Never run. |
| `scripts/feed-check.sh` | Prints the status line that the schedule alert reads. Runs daily in Azure. | Ran in Azure inside the server image and logged its line. |
| `scripts/Common.ps1` | Helpers shared by the scripts. | Used by the deployment. |
| `otp.bicep` | The trip planner (OpenTripPlanner) as a separate container app. References the environment, registry and identity without changing them. | Deployed 2026-11-29; what-if showed one create and every other resource ignored. |
| `otp/Dockerfile`, `otp/otp-config.json` | Trip planner image with the MBTA graph built in. | Built, pushed and running. |
| `scripts/Build-TripPlannerImage.ps1` | Downloads the schedule and street data and builds that image. Pushes nothing. | Run as part of the deployment, except the street-data step, whose commands were run by hand first and then copied in. |
| `scripts/Deploy-TripPlanner.ps1` | Builds, pushes and deploys the trip planner. `-WhatIf` creates nothing. | Run for real once. Its carrying-over of bound domains on a redeployment was fixed afterwards and checked with `-WhatIf` only. |
| `scripts/Set-TripPlanner.ps1` | Shows whether the trip planner is awake, asleep or off; turns it off and on. | Each of the three run against Azure. |
| `scripts/Test-TripPlanner.ps1` | Plans one trip with the query the iPhone app sends. | Run against the local container and the one in Azure. |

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

## Trip planner (test)

OpenTripPlanner 2.10.0 in its own container app, `ca-oba-mbta-otp`, 1 vCPU
and 2 GiB, at `https://mbta-otp.merrimackcomputer.club`. The iPhone app
(26.4.0 and later) uses it when the region is added with
`otp-graphql-url=https://mbta-otp.merrimackcomputer.club/otp`.

It is billed only while a replica is running: about $0.11 an hour at the
prices read on 2026-11-27. With no requests for ten minutes it goes to sleep
(zero replicas, nothing billed) and the next request wakes it. Measured in
Azure on 2026-11-29: a request that wakes it is answered in about 50 seconds,
later ones in about a second. The app gives up after 60 seconds, so if the
first trip plan fails, try again.

Anything on the internet that requests the address wakes it for ten minutes.
On 2026-11-29 that happened constantly: over two hours it slept for about
three minutes in total, which is about $2.50 a day. It was therefore turned
Off that evening, and Off is the state to leave it in between tests; nothing
can wake it then.

Azure's 15-minute replica chart hides short sleeps. To see whether it really
slept, look for "OTP shutdown started" and "OTP STARTING UP" in its console
log, or run `Set-TripPlanner.ps1`.

```powershell
.\infra\scripts\Set-TripPlanner.ps1              # Awake, Asleep or Off
.\infra\scripts\Set-TripPlanner.ps1 -State Off
.\infra\scripts\Set-TripPlanner.ps1 -State On    # starts it and waits until it answers
.\infra\scripts\Deploy-TripPlanner.ps1           # rebuild from the newest schedule and redeploy
```

- The graph holds the schedule that was current when the image was built.
  After the schedule's end date the planner finds no transit; rebuild then.
- It plans from the schedule only. Live delays are not fed to it.
- Street data covers Massachusetts and Rhode Island inside the box
  `-71.95,41.50,-70.15,42.90`. Building the graph needs about 4 GB of memory
  in Docker and takes about three minutes.
- Azure cannot issue or renew the free certificate for a custom domain while
  the app is Off. The domain was bound by hand on 2026-11-29 (`az containerapp
  hostname add`, then `hostname bind --validation-method CNAME`) while the app
  was awake; the certificate runs to 2027-05-29. `Deploy-TripPlanner.ps1`
  keeps the binding on a redeployment (checked with `-WhatIf` only). Whether
  renewal works while the app is merely asleep is not known.

### Application Insights for the trip planner: available, off

The image carries the same Application Insights agent as the API server, and
`Deploy-TripPlanner.ps1 -AppInsights` (`enableAppInsights` in `otp.bicep`)
loads it. It is off because of what it does to start-up, measured on this
computer on 2026-11-29 with 1 CPU and 2 GiB:

| | Without the agent | With the agent |
| --- | --- | --- |
| First measurement, two runs each | 20 s, 20 s | 74 s, 72 s |
| An hour later, computer running slower | 42 s, 44 s | 202 s, 169 s |

In Azure the wake-up from sleep took 49 seconds without the agent and the
iPhone app waits 60, so with the agent the first trip plan after a sleep
would fail. Two CPUs (36 s against 20), a quicker compiler setting and a
reduced set of instrumentations did not close the gap. Memory was not the
problem: about 60 MB more. None of this was measured in Azure.

With the agent on, tested locally against the real Application Insights:

- Trip plans appear as requests named `POST /gtfs/v1/` under the role
  `oba-otp`, apart from the server's (`oba-api`). All 6 of 6 were recorded.
- Sampling is by rate (`telemetryMaxRequestsPerSecond`, 0.5): everything is
  kept at a trickle and a flood is capped at about 1,800 requests an hour.
- Health checks are not recorded; log lines are kept from warning level up.
- Data volume was about 0.33 MB per awake hour plus under 1 KB per request.

It becomes a reasonable thing to turn on if the trip planner ever runs all
the time, where start-up time no longer matters. Without it, Azure's own
request count is in the portal: `ca-oba-mbta-otp`, Metrics, Requests.

## SQL Server (image support only; nothing in Azure uses it)

The server image carries Microsoft's SQL Server JDBC driver next to the MySQL
and PostgreSQL ones. That is the whole change: no OneBusAway configuration
file was altered, because Hibernate works out the SQL Server dialect from the
connection, as it already does for its main tables on PostgreSQL. With the
PostgreSQL settings the image renders exactly the same configuration as
before (same checksums), and the template still creates PostgreSQL.

To run against SQL Server, start the container with:

```
JDBC_DRIVER=com.microsoft.sqlserver.jdbc.SQLServerDriver
JDBC_URL=jdbc:sqlserver://<host>:1433;databaseName=oba_database;encrypt=true
JDBC_USER=<login>
JDBC_PASSWORD=<password>
```

For a local SQL Server container, whose certificate is self-signed, add
`;trustServerCertificate=true` to the URL.

**Create the database with the collation `Latin1_General_100_CS_AS_SC_UTF8`.**
The collation cannot be changed afterwards in any practical way. With SQL
Server's default collation the server still runs, but two things differ from
PostgreSQL: API keys match in any letter case (`ORG.ONEBUSAWAY.IPHONE` is
accepted), and text outside Western European characters is stored as `?`.

Tested on 2026-11-29 on this computer, against SQL Server 2022 in a container,
with the image built from the production bundle:

- First start on an empty database: the server created its own 15 tables (124
  columns, 12 foreign keys, the same as on PostgreSQL), registered the app
  keys, and served agencies, 367 routes, live vehicles and predicted arrivals.
- Keys: the iPhone and Android keys got 200; an unknown key, `TEST` and no key
  got 401. With the collation above, a key in the wrong letter case got 401.
- Second start against the same tables: came up, no duplicate keys, no schema
  changes, no database errors in the log.
- The same image against PostgreSQL 16 in the same session gave the same
  tables, rows and answers.

Not tested: Azure SQL Database itself, including whether its smallest tier
keeps up with the service alerts the server writes; the Application Insights
agent alongside the SQL Server driver; signing in with a managed identity,
which per Microsoft's documentation also needs the `azure-identity` library
and its dependencies added to the image.

## Database sign-in without a password (proven, not switched on)

The server can sign in to PostgreSQL as the container app's managed identity
(`id-oba-mbta-app`) with a Microsoft Entra token instead of a password:
`dbSignIn = 'ManagedIdentity'` in `main.bicep`. **The live server uses the
password (`dbSignIn = 'Password'`).** It ran on the identity from 00:32 to
00:51 UTC on 2026-11-30 and was put back before a pause, because one thing
had not yet been seen: Azure renewing the token for a server that has been up
longer than the token's 24 hours.

How it works:

- `image/dbauth/ManagedIdentityAuthenticationPlugin.java` is a small class
  the PostgreSQL driver calls whenever it opens a connection. It asks the
  identity endpoint inside the container for a token and hands it over as the
  password. It uses only the JDK. Each fetch writes a line starting
  `oba-dbauth:` to the console log.
- The database server accepts Microsoft Entra sign-in beside passwords, and
  the identity is one of its administrators (`modules/db-entra-admin.bicep`).
- The identity's tables live in a second database, `oba_identity`. The
  password login's tables stay in `oba_database`. Nothing is copied between
  them; the server recreates its tables and app keys at start.
- `oba-db-check` in the image signs in the same way and runs one statement.
  The manual job `caj-oba-mbta-dbcheck` (created by hand, not in the template)
  runs it inside the virtual network; its output is in the job's console log.

Tested (details in the commit message and the session notes):

- On this computer, with a stand-in token service: the full server started
  with no password; when the token was replaced and every connection closed,
  it reconnected with the new token.
- In Azure: a job, a temporary copy of the server, the live server and a
  second instance added by scaling each fetched a token and signed in. No
  request to the live server failed during either switch.

Not tested: a renewal after 24 hours in Azure; `dbAllowPasswordSignIn = false`;
deploying any of this through the template (it was applied with the CLI, and
the template was then written to match).

To resume: switch the server to the identity, leave it for more than a day
with password sign-in still enabled, force a reconnect, and look for a second
`oba-dbauth: fetched` line from the same instance.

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

## Scaling out

The server normally runs one instance and may run two (`apiMaxReplicas`).
Azure adds the second while the server receives more than 15 requests a
second (`scaleOutRequestsPerSecond`; counted over the past 15 seconds) and
removes it about five minutes after traffic drops. A second instance costs
about 11 cents an hour while it exists. `alert-oba-mbta-scaled-out` emails
when more than one instance is running, and again when it is back to one.

Tested in Azure on 2026-11-29 with 22 requests a second for seven minutes:

- The second instance was created 14 seconds after the load began and took
  traffic about 85 seconds later. None of 9,240 requests failed.
- Database connections peaked at 14 with two instances (10 to 13 with one);
  the database allows 85. The connection pool is not a constraint at two.
- The second instance was removed about five minutes after the load stopped.
- Replacing a revision (one old and one new instance for a minute or two)
  did not count as "more than one instance", so deployments do not email.

Known effects of running two:

- Each instance downloads the MBTA feeds on its own 30-second cycle, and
  requests alternate between them. Asking for the same stop once a second, the
  answer changed between consecutive requests about half the time with two
  instances (3 times in 59 with one) and sometimes went back to the earlier
  answer. The differences are the size of one normal feed update.
- The memory alert reads the average across instances, so a fresh second
  instance can hide a first one that is near its limit.
- A spike shorter than about a minute and a half gets no help: the second
  instance is not ready before it is over.

## Availability test: off

The outside availability test (`avail-oba-mbta-api`) and its alert
(`alert-oba-mbta-not-answering`) were switched off on 2026-11-29 to stop the
test's charge, about $8 a month. Both still exist, disabled, and the template
now creates them disabled (`enableAvailabilityTest`, default `false`).

While it is off, nothing checks the server from outside and no email says
"the server is not answering". What remains: the restart alert (the container
crashed or failed its own liveness check and was restarted), the memory alert,
the database-health alert and the schedule alert.

To switch both back on:

```powershell
$rg = az group show --name rg-oba-mbta --query id -o tsv
az resource update --ids "$rg/providers/Microsoft.Insights/webtests/avail-oba-mbta-api" --api-version 2022-06-15 --set properties.Enabled=true
az resource update --ids "$rg/providers/Microsoft.Insights/metricAlerts/alert-oba-mbta-not-answering" --api-version 2018-03-01 --set properties.enabled=true
```

and change the default of `enableAvailabilityTest` in `main.bicep` to `true`,
or the next template deployment turns them off again.

## Running Deploy.ps1 again

It generates a new database password each run and updates both the database
and the server with it. **It would also remove the custom domain
`mbta.merrimackcomputer.club` from the API server**, which was bound by hand
after the first deployment and is not in the template; bind it again
afterwards, or use `Update-Bundle.ps1`, which leaves domains alone. The
budget's start date is the first
of the current month; if a rerun in a later month is refused for that reason,
pass `-BudgetAmount 0`, which leaves the existing budget alone. This has not
been tried.
## Secrets

None are stored here. `Deploy.ps1` generates the database password in memory
and passes it to Azure through a temporary parameter file that it deletes. The
password then exists in two places: the PostgreSQL server (administrator
`oba_admin`) and the container app's secret `jdbc-password`. To change it, run
`Deploy.ps1` again.
