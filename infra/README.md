# Azure deployment

OneBusAway for the MBTA on Azure Container Apps, with an Azure SQL database
and Application Insights. Everything is described in Bicep templates; the
scripts only order the steps.

**Status: running** in resource group `rg-oba-mbta` in `centralus`, at
`https://mbta.merrimackcomputer.club`. First deployed on 2026-11-27; moved on
2026-11-30 from a virtual network and PostgreSQL to no virtual network and
Azure SQL (see "What changed on 2026-11-30"). These resources are billed,
about $3.60 a day since the server's container was enlarged on 2026-12-02
($2.95 before), until the group is deleted.

## Files

| File | What it does | Checked how |
| --- | --- | --- |
| `main.bicep` | Database, registry, monitoring, Container Apps environment, budget alert. | Deployed. |
| `modules/app.bicep` | The API server, the daily feed check, the hourly database check, the availability test and the alerts. | Deployed. |
| `image/Dockerfile` | Server image with the schedule bundle, the Application Insights agent, the SQL Server driver and the token classes built in. | Built, pushed and running. |
| `image/dbauth/*.java` | Fetch a token for the managed identity and hand it to the JDBC driver; `oba-db-check`. | The SQL Server class and `oba-db-check` run in Azure. The PostgreSQL class ran in Azure on 2026-11-30 before its token code was moved into a shared class, and has not been run since. |
| `image/route_short_names.py` | Gives a short name to the routes the MBTA publishes without one. The rule is in this file and nowhere else. | Run in every image build since 2026-11-30; the build fails if a new name clashes with another route's. |
| `image/federation-overrides.xml` | One setting added to the server's configuration: how long a subway vehicle's live record stays usable. See "Live data on the Red, Orange and Blue lines". | In the image running since 2026-12-02. Tested locally beside the previous image, then on production. |
| `scripts/Build-BundleImage.ps1` | Downloads the feed and builds that image. Pushes nothing. | Run. |
| `scripts/Deploy.ps1` | Runs the deployment in order. `-WhatIf` creates nothing. | Run for real several times on 2026-11-30, with `-Image`, with and without `-DbSignIn Password`. The path that builds the image itself, and `-WhatIf`, have not been run since it was rewritten that day. |
| `scripts/Initialize-Database.ps1` | Creates the database user the server signs in as; with `-Query`, runs one statement as you. | Run. |
| `scripts/Update-Bundle.ps1` | Builds an image from the newest feed and the current recipe, and switches the server to it. | Run for real on 2026-11-30 for a change of recipe with the same feed: no request failed during the switch. Not yet run for a new feed. |
| `scripts/feed-check.sh` | Prints the status line that the schedule alert reads. Runs daily in Azure. | Runs in Azure. |
| `scripts/db-check.sh` | Signs in to the database as the server does and prints a status line the same alert reads. Runs hourly in Azure. | Runs in Azure. |
| `scripts/Common.ps1` | Helpers shared by the scripts. | Used by the deployment. |
| `otp.bicep` | The trip planner (OpenTripPlanner) as a separate container app. References the environment, registry and identity without changing them. | Deployed. |
| `otp/Dockerfile`, `otp/otp-config.json` | Trip planner image with the MBTA graph built in. | Built, pushed and running. |
| `scripts/Build-TripPlannerImage.ps1` | Downloads the schedule and street data and builds that image. Pushes nothing. | Run as part of the first deployment, except the street-data step, whose commands were run by hand first and then copied in. |
| `scripts/Deploy-TripPlanner.ps1` | Builds, pushes and deploys the trip planner. `-WhatIf` creates nothing. | Run for real, the last time with `-Image`. Its carrying-over of bound domains on a redeployment has been checked with `-WhatIf` only. |
| `scripts/Set-TripPlanner.ps1` | Shows whether the trip planner is awake, asleep or off; turns it off and on. | Showing the state was run against the current app. Off and On were run against the first one, before the app was renamed. |
| `scripts/Test-TripPlanner.ps1` | Plans one trip with the query the iPhone app sends. | Run against the one in Azure. |
| `maglev-test.bicep` | A test of Maglev, the Go rewrite of the server, as a separate container app with its own identity. References the environment and registry without changing them. | Deployed. |
| `maglev/Dockerfile`, `maglev/config.json` | Maglev image with the short-named feed and the SQLite database built from it. | Built, pushed and running. |
| `scripts/Build-MaglevImage.ps1` | Downloads the feed and builds that image. Pushes nothing. | Run, also with `-FeedUrl` and `-FeedLastModified` for an archived feed. The `-MaglevImage` option has not been run. |
| `modules/maglev-revision.json` | Maglev as a revision of the server's own container app: image, size, probes, always one replica. | Running since 2026-12-02. |
| `scripts/Set-MaglevSplit.ps1` | Starts that revision and gives it a share of the server's traffic; takes the share away; stops the revision. | Run for real on 2026-12-02 against the server: starting with no traffic, 10%, back to 0, `-Remove`, starting again, `-Status`. On 2026-12-05: a new revision replacing a running one, `-ExtraApiKeys`, and 100%. `-RestoreSingleMode`, `-StopJava` and `-StartJava` have not been run. |
| `scripts/Deploy-MaglevTest.ps1` | Builds, pushes and deploys the Maglev test; `-Remove` deletes it. `-WhatIf` creates nothing. | Run for real on 2026-12-02: with and without `-Image`, with `-SleepAfterSeconds`, and `-Remove`. `-MinReplicas 1` has not been run. |
| `scripts/Set-MaglevTest.ps1` | Shows whether the Maglev test is awake, asleep or off; turns it off and on. | Showing the state was run. Off and On have not been run. |
## See what would be created

```powershell
.\infra\scripts\Deploy.ps1 -AlertEmail you@example.com -WhatIf
```

## Deploy

Needs the Azure CLI signed in (`az login`) as a user, and Docker Desktop
running.

```powershell
.\infra\scripts\Deploy.ps1 -AlertEmail you@example.com
```

It prints the server address and a link that adds the server to the
OneBusAway phone app. You become the Microsoft Entra administrator of the
database server; the server itself signs in as its managed identity.

It can be run again on what exists. It keeps the custom domain bound to the
server, changes no data, and starts a new revision of the server (the old
one serves until the new one answers). `-Image oba-mbta-api:<tag>` skips the
build and uses an image that is already in the registry and on this computer.

The budget's start date is the first of the current month; if a rerun in a
later month is refused for that reason, pass `-BudgetAmount 0`, which leaves
the existing budget alone. This has not been tried.
## When the MBTA publishes a new schedule, or the image recipe changes

The "schedule or database needs attention" alert is meant to email you when
a new feed is published. Then, or after changing anything in `infra/image`,
with Docker Desktop running:

```powershell
.\infra\scripts\Update-Bundle.ps1
```

It builds the image, pushes it, and starts a new revision of the server; the
old revision serves until the new one answers. If the running server already
runs exactly this image it does nothing.

Image tags look like `feed-20261127T215729Z-7bd1bf9d`: the feed's publication
time, then a fingerprint of everything in `infra/image` except the feed. A
new feed or a changed recipe therefore gets a new tag, and the image it
replaces stays in the registry. To go back to one:

```powershell
az acr repository show-tags -n <registry> --repository oba-mbta-api
az containerapp update -g rg-oba-mbta -n ca-oba-mbta-api-v2 --image <registry>.azurecr.io/oba-mbta-api:<tag>
```

Going back with the CLI has not been tried.

**While Maglev runs beside the server** (see "Maglev beside the Java server")
`Update-Bundle.ps1` and `Deploy.ps1` stop without changing anything and say
why. The order is then: end the split, update, start the split again with a
Maglev image built on the same feed.

```powershell
.\infra\scripts\Set-MaglevSplit.ps1 -RestoreSingleMode
.\infra\scripts\Update-Bundle.ps1
$m = .\infra\scripts\Build-MaglevImage.ps1          # then push it; see that section
```

## Route short names

The phone apps label a route by its short name, and where a route has none
they show the kind of vehicle ("Subway", "Rail", "Ferry"). The MBTA's feed
leaves the short name empty for 27 routes: Red, Orange, Blue and Mattapan,
the commuter rail lines, the ferries, and the CapeFLYER.

`image/route_short_names.py` fills them in before the bundle is built, so no
fork of OneBusAway is involved:

- the long name without a final " Line" or " Service": "Orange",
  "Fitchburg", "Framingham/Worcester", "Foxboro Event";
- ferries keep their whole name: "Lynn Ferry";
- a route that already has a short name is never touched (Green Line B, C, D
  and E stay "B", "C", "D", "E").

To change the names, edit `short_name_for()` or add a route to `OVERRIDES` in
that file and run `Update-Bundle.ps1`. To see what a feed would get without
changing anything:

```powershell
python infra\image\route_short_names.py infra\image\mbta_gtfs.zip --check
```

Two effects on what the API returns:

- In arrivals, `routeShortName` used to carry the long name when there was
  no short one ("Orange Line"); it is now the short name ("Orange").
  `routeLongName` is unchanged for these.
- Where the new short name equals the long name (the ferries and the
  CapeFLYER), the build tool upstream uses (`gtfstidy`) empties the long name,
  because a feed is not supposed to repeat one in the other. Those nine
  routes now have `longName` empty; no route did before.

The trip planner has its own copy of the schedule and is not changed by this.
## Live data on the Red, Orange and Blue lines

OneBusAway uses a vehicle's live record for five minutes, except on routes
of GTFS type 1 (subway: the Red, Orange and Blue lines), where it stops
after 30 seconds (`_statelessAvlOffset` in `BlockLocationServiceImpl`, added
upstream in December 2023 for New York's subway and still there). The age
is counted from the timestamp the MBTA puts on each trip update, which is
typically 20 to 35 seconds old when fetched, and the server fetches every 30
seconds. So most heavy-rail trips had no live data, and the iPhone app said
"No real-time tracking available for this route". The Green Line and
Mattapan are type 0 and were never affected.

`image/federation-overrides.xml` sets the limit to 300 seconds, the same as
every other mode. The image build inserts it into the configuration template
the upstream image renders at each start; no OneBusAway code is changed. To
try another value without rebuilding, set `SUBWAY_RECORD_MAX_AGE_SECONDS` on
the container app. From the feed's timestamps, 120 would keep about 91 to
96% of what 300 gives.

Measured on production on 2026-12-02, 20 rounds over five minutes before
and after (arrivals in the next 30 minutes that carry a prediction):

| | Before | After |
| --- | --- | --- |
| Park Street, Red southbound / northbound | 14% / 10% | 71% / 60% |
| Harvard, southbound / northbound | 15% / 10% | 57% / 54% |
| Alewife | 7% | 57% |
| Ashmont | 11% | 91% |
| Downtown Crossing, Orange | 14% | 100% |
| State, Blue | 17% | 100% |
| Bus stop 110 | 100% | 100% |

- **What a longer limit costs in accuracy.** Of 514 heavy-rail arrivals
  shown with live data afterwards, 75% agreed with the MBTA's own prediction
  within a minute, 20% were a train's delay carried over to its next trip
  (as OneBusAway does for buses), and 5% were one to three minutes off, all
  resting on records about two and a half minutes old. None was shown for a
  train the feed said had already passed.
- **What it does not fix.** The MBTA runs some trains on trips it adds on
  the day (`ADDED-…`, a quarter to a third of Red Line trains when measured).
  OneBusAway takes one block per vehicle from the first trip update the feed
  lists for it, so a train on an added trip, and often its next scheduled
  trip, gets no live data. That needs a change in OneBusAway
  (`GtfsRealtimeTripLibrary`); no upstream issue for either point was found
  on 2026-12-02.
- **Processing.** No measurable difference at rest. At 6.5 requests a second
  aimed at rail stops, CPU went from 0.09 to 0.12 of a core, because twice
  as many arrivals carry predictions.

## Trip planner (test)

OpenTripPlanner 2.10.0 in its own container app, `ca-oba-mbta-otp-v2`, 1 vCPU
and 2 GiB, at `https://mbta-otp.merrimackcomputer.club`. The iPhone app
(26.4.0 and later) uses it when the region is added with
`otp-graphql-url=https://mbta-otp.merrimackcomputer.club/otp`.

It is billed only while a replica is running: about $0.11 an hour at the
prices read on 2026-11-27. With no requests for ten minutes it goes to sleep
(zero replicas, nothing billed) and the next request wakes it. Measured in
Azure on 2026-11-29: a request that wakes it is answered in about 50 seconds,
later ones in about a second (41 seconds on 2026-11-30, in the environment
without a virtual network). The app gives up after 60 seconds, so if the
first trip plan fails, try again.

Anything on the internet that requests the address wakes it for ten minutes.
On 2026-11-29 that happened constantly: over two hours it slept for about
three minutes in total, which is about $2.50 a day. It was therefore turned
Off that evening; nothing can wake it then. It was started again from the
portal a few hours later and has been in sleep-when-idle mode since, awake
for roughly a third of the time on 2026-11-30.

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
- Its custom domain is described under "Custom domains".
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
request count is in the portal: `ca-oba-mbta-otp-v2`, Metrics, Requests.

## Maglev (test)

[Maglev](https://github.com/OneBusAway/maglev) is the OneBusAway project's
rewrite of the API server in Go. It runs here as a second, separate server
for trying on a phone: container app `ca-oba-mbta-maglev-test`, 0.75 vCPU and
1.5 GiB, on the address Azure generates for it. The server the phones use is
not involved, and nothing is routed to Maglev unless a phone is pointed at it.

```powershell
.\infra\scripts\Deploy-MaglevTest.ps1 -WhatIf   # shows what would change
.\infra\scripts\Deploy-MaglevTest.ps1           # build from the newest feed, push, deploy
.\infra\scripts\Set-MaglevTest.ps1              # Awake, Asleep or Off
.\infra\scripts\Set-MaglevTest.ps1 -State Off   # nothing can wake it, nothing is billed
.\infra\scripts\Deploy-MaglevTest.ps1 -Remove   # delete the app and its identity
```

The deployment prints the address and a link that adds it to the iPhone app
as a region called "Maglev trial MBTA".

**What is in it.** The image (`maglev/Dockerfile`) is the published Maglev
build, unchanged, pinned by commit and digest, plus three things: the MBTA
feed with the short names from `image/route_short_names.py`, the SQLite
database Maglev builds from that feed, and `maglev/config.json`. Maglev
finds the database already matches the feed and starts in seconds. It needs
`cdn.mbta.com` for live data only, not to start.

- **Database:** the SQLite file in the image. It does not use Azure SQL.
- **Identity:** its own, `id-oba-mbta-maglev-test`, which may pull images
  and nothing else. The other apps' identity can sign in to the Azure SQL
  database, and a test of new software should not be able to.
- **Keys:** the same two app keys the server accepts. Maglev also insists on
  a "protected" key, which guards the listing of problem reports; each
  deployment generates a new one into the app's secret
  `maglev-protected-api-key`.
- **Schedule:** the feed in the image. To move to a newer feed, or a newer
  Maglev (change the pin in `maglev/Dockerfile`), run `Deploy-MaglevTest.ps1`
  again. Nothing emails when its feed is out of date: the daily feed check
  speaks for the Java server only.

**Cost** (prices read 2026-12-02). Nothing while asleep. About 8.1 cents an
hour while awake, and it stays awake for an hour after the last request
(`-SleepAfterSeconds`; ten minutes at first, lengthened the same day because
every pause then cost the phone a 50-second wait).
Kept awake all month (`-MinReplicas 1`) it would be about $59.10.

**Size.** It began at 0.5 vCPU and 1 GiB (5.4 cents an hour, $39.40 a month
kept awake) and was moved up one step the same day. Nothing the iPhone app
does needed the step: memory and processor use at rest were far below the
smaller size too. What changed is under "Measured" and "Known differences".
`-Cpu 0.5` goes back.

**Measured in Azure on 2026-12-02**, at 0.5 vCPU unless marked:

- First request to a sleeping app: answered in 48 and 52 seconds (two
  tries). Later ones in 0.2 to 0.6 seconds. Of the 48 seconds, Azure spent
  about 18 fetching the image and creating the container, Maglev 6 starting,
  and Azure about 20 more before it passed the waiting request on.
- A new deployment: Maglev was listening 20 seconds after Azure scheduled
  the replica. At 0.75 vCPU: 18 seconds, of which Maglev starting took 2
  instead of 6. The wait for a sleeping app was not measured again.
- At rest: 160 to 180 MiB of memory by Azure's working-set figure, and 0.003
  of a core. While answering about 190 test requests in two minutes: at most
  0.06 of a core. At 0.75 vCPU at rest: 151 to 168 MiB, and 0.31 GiB at
  most, while answering `vehicles-for-agency`.
- Logs: one line per request, including the health check every five
  seconds, which comes to about 0.5 MB an hour while awake.

**What wakes it.** Any request to its address, and also reading its logs
with `az containerapp logs show`, which requests the address first. To read
the logs of a sleeping app without waking it, query
`ContainerAppConsoleLogs_CL` in the Log Analytics workspace.

**Open to anyone without a key**, unlike the Java server: `/healthz`, a
welcome page at `/`, and `/metrics`, which shows how many requests each API
call has had and how long they took. It holds no keys and nothing about who
asked. Maglev has no setting to turn it off, and Container Apps can restrict
an app only as a whole, by address.

**Known differences from the Java server**, measured against it on
2026-12-02:

- Opening an arrival whose vehicle is still on an earlier trip of its run
  gets "not found" from `arrival-and-departure-for-stop`: 42 of 75 arrivals
  that carried a vehicle. `trip-details` answered for all 75. Fixed upstream
  on 2026-12-02 (OneBusAway/maglev#2317); the test app still runs the build
  before the fix until `Deploy-MaglevTest.ps1` is run again.
- `vehicles-for-agency/1` takes Maglev about six seconds of processor time
  for 585 vehicles, and Maglev drops any answer that takes over ten seconds
  to produce. At 0.5 vCPU it gave no answer within 60 seconds, three times.
  At 0.75 vCPU it answered in about 8 seconds, three times, and two requests
  at once both got no answer. The Java server answers in about a second.
  The iPhone app does not use this call: its vehicle map reads
  `vehicle-positions-for-agency`, which answered in 0.3 seconds.
- Problem reports sent from the app are stored inside the container and are
  gone each time it sleeps.
- It predicted 12 of 14 Red Line arrivals at Harvard where the Java server
  predicted 1 of 13, and lists every stop on the map where the Java server
  stops at a limit.

## Maglev beside the Java server (traffic split)

**Since 2026-12-05 Maglev answers every request** to
`mbta.merrimackcomputer.club`: its revision has 100% and the Java revision
is kept running with none, as the way back. The rest of this section was
written for the 10% split of 2026-12-02 and still describes how the two
revisions are arranged.

```powershell
.\infra\scripts\Set-MaglevSplit.ps1 -MaglevPercent 0   # GO BACK: Java 100% (about 30 seconds while Java is running)
.\infra\scripts\Set-MaglevSplit.ps1 -StopJava          # stop Java and its charge; not yet run
.\infra\scripts\Set-MaglevSplit.ps1 -StartJava         # start it again (a few minutes), before going back; not yet run
```

- **Revision:** 1 vCPU and 2 GiB, image
  `oba-mbta-maglev:feed-20261203T210112Z-0772fd4-e7f1385f`: the MBTA feed
  of 2026-12-03, which runs to 2027-04-03. 1 vCPU because of
  `vehicles-for-agency/1`, which a monitor calls every two minutes and which
  Maglev drops if it takes over ten seconds; riders' calls were answered at
  0.5 vCPU too.
- **Keys:** the secret `maglev-api-keys` on the app holds every key Maglev
  accepts (`GTFS_API_KEYS`): the two phone-app keys from
  `maglev/config.json` and any passed once with `-ExtraApiKeys`. Keys that
  are not public are in the secret only.
- **A new MBTA feed:** build and push the Maglev image, then
  `Set-MaglevSplit.ps1 -Image <image> -MaglevPercent 100`. The new revision
  is checked on its own address before it replaces the old one.
  `Update-Bundle.ps1` and `Deploy.ps1` are for the Java server and still
  refuse to run.
- **Going back to Java** also goes back to its schedule, the feed of
  2026-11-27, until `Update-Bundle.ps1` is run for it.
- **Not yet changed for Maglev:** the daily feed check still compares the
  MBTA's feed with the Java image's, and the memory alert's threshold is
  above anything a 2 GiB container can reach.
- **Measured at the switch:** a request to the server every five seconds
  through every step, 327 of 327 answered, the slowest in 0.48 seconds. In
  the 18 minutes after, all 216 came from Maglev. The monitor's
  `vehicles-for-agency/1` took 2.6 to 2.8 seconds, late in the evening with
  about 325 vehicles out; midday has not been measured at this size.

Since 2026-12-02 Maglev also runs **inside the server's own container app**,
`ca-oba-mbta-api-v2`, as a second revision, and at first got 10% of the
requests to `mbta.merrimackcomputer.club`, the Java server the other 90%.
This is real traffic: the region is in OneBusAway's public list. The test
app above is separate and unchanged.

```powershell
.\infra\scripts\Set-MaglevSplit.ps1 -Status          # the two revisions and their shares
.\infra\scripts\Set-MaglevSplit.ps1 -MaglevPercent 0 # ROLL BACK: Java 100%, Maglev left running
.\infra\scripts\Set-MaglevSplit.ps1 -MaglevPercent 10
.\infra\scripts\Set-MaglevSplit.ps1 -Remove          # Java 100% and Maglev stopped; nothing more billed for it
.\infra\scripts\Set-MaglevSplit.ps1 -RestoreSingleMode   # -Remove, then the app as it was before the split
```

Starting it, the first time or after `-Remove`, needs a Maglev image in the
registry that holds the same feed as the Java image:

```powershell
$m = .\infra\scripts\Build-MaglevImage.ps1
az acr login --name <registry>
docker tag $m.Image <registry>.azurecr.io/$($m.Image); docker push <registry>.azurecr.io/$($m.Image)
.\infra\scripts\Set-MaglevSplit.ps1 -Image $m.Image -MaglevPercent 0    # running, no traffic
.\infra\scripts\Set-MaglevSplit.ps1 -MaglevPercent 10
```

**How it is set up.**

- The app is in multiple-revision mode and each revision's share is given
  **by name**. A new revision of either kind gets nothing until this script
  gives it a share.
- The Maglev revision (`modules/maglev-revision.json`) is 0.5 vCPU and 1 GiB
  and always has one replica, so its share of riders never waits for a start.
  `/healthz` is its readiness probe.
- It has the label `maglev`, which gives it an address of its own whatever
  its share: `https://ca-oba-mbta-api-v2---maglev.<environment domain>`. The
  script checks that address answers before giving Maglev any traffic.
- **Same feed.** A phone gets a trip or a stop from one server and may ask
  the other about it, and each request is drawn separately: Azure has no
  sticky sessions with a traffic split. The script refuses a Maglev image
  whose tag names a different feed from the Java image's. If the Java image
  is on an older feed than the MBTA's current one, build Maglev on the
  archived copy: find it in <https://cdn.mbta.com/archive/archived_feeds.txt>
  and pass `-FeedUrl <archive url> -FeedLastModified "<the Java image's
  FEED_LAST_MODIFIED>"` to `Build-MaglevImage.ps1`.
- **Identity.** Identities belong to the app, not to a revision, so the
  Maglev revision can ask for tokens as `id-oba-mbta-app`, the Java server's
  user in the database. Maglev does not use it. There is no setting that
  keeps it from one revision only. The separate test app has an identity of
  its own for this reason.

**Do not, while the split exists:**

- Edit the app in the portal with "Create new revision" or "Edit and
  deploy". The portal starts from the newest revision, which is Maglev's,
  and a portal save has before now turned the HTTP probes into TCP checks.
- Run `az containerapp update` on the app, for the same reason.
- Change the revision mode to Single. Single mode serves the newest
  revision, which is Maglev's: it would get all traffic.

`Deploy.ps1` and `Update-Bundle.ps1` check for this and stop.

**Cost** (prices read 2026-12-02): the Maglev revision is always on, about
5.4 cents an hour, $39.40 a month, on top of the Java server's $98.55. With
the database ($4.90) and the registry ($5) and after the free monthly grant
($5.40) that is about $142.50 a month before anything billed by use.

**What was seen on 2026-12-02.**

- Changing the app to multiple-revision mode made Azure replace the Java
  revision's replica: a new one was started at once and the old one served
  until it was ready, three minutes later. No request failed. Expect the
  same when `-RestoreSingleMode` changes the mode back.
- Nothing else restarted the Java replica: not the new secret, the Maglev
  revision, the label, or any change of shares.
- A request every five seconds to the server's address, through every step:
  212 of 212 answered, the slowest in 0.46 seconds. With the split on, 8 of
  46 came from Maglev.
- Roll-back took 27 seconds from the command to Java having everything.
- The memory alert averaged over both revisions and fell from about 1,540
  MiB to about 840, so it could no longer fire. It now reads each revision
  by itself (`modules/app.bicep`; the live alert was changed to match).
- `-RestoreSingleMode` has not been run. It starts a fresh copy of the Java
  revision, because single mode serves the newest revision, and changes the
  mode only once that copy has all traffic. At every step one Java revision
  holds 100%.

**What the 10% get that the 90% do not:** see "Known differences" above,
except the "not found" for single arrivals, which the build used here
(upstream `0772fd4c`) no longer has: 64 of 64 arrivals with a vehicle on
another trip answered. Also on the server's address, one request in ten and
without a key: `/metrics`, `/healthz` and Maglev's welcome page. And
Application Insights records the Java server's requests only.

## Database: Azure SQL, identity sign-in only

The database is Azure SQL Database, `oba_database` on the server
`sql-oba-<suffix>`, on the Basic tier (5 DTUs, 2 GB). The server image carries
Microsoft's SQL Server JDBC driver; no OneBusAway configuration file was
altered, because Hibernate works out the SQL Server dialect from the
connection. OneBusAway creates its 15 tables and registers the phone apps'
keys the first time it starts.

**Who can get in.** There is no virtual network, so the database is reached
over its public endpoint. Three things stand between it and the internet:

- **Sign-in.** The database server accepts Microsoft Entra sign-in only. SQL
  logins and passwords are refused for every account, so there is no password
  to guess or leak.
- **Two accounts.** You (whoever ran `Deploy.ps1`) are the administrator. The
  server signs in as the container app's managed identity,
  `id-oba-mbta-app`, which `Initialize-Database.ps1` creates as a database
  user that can read, write and create or alter tables, and nothing else.
- **Firewall.** One rule, "allow Azure services". **It admits connections
  from anything running inside Azure, including other customers'
  subscriptions**, and nothing from the rest of the internet. A Container
  Apps environment without a virtual network has no fixed addresses of its
  own to list instead. Anyone admitted still has to sign in.

**How the server signs in.** The JDBC URL names
`org.onebusaway.mbta.dbauth.SqlServerManagedIdentityToken`
(`image/dbauth/`). The driver calls it whenever it opens a connection; it
asks the identity endpoint inside the container for a token and hands it
over. It uses only the JDK. Each fetch writes a line starting `oba-dbauth:`
to the console log. A token lasts 24 hours and is fetched again when a
connection is opened with less than ten minutes of it left.

**Collation.** The database is created with
`Latin1_General_100_CS_AS_SC_UTF8`, and that cannot be changed afterwards in
any practical way. With SQL Server's default collation API keys would match
in any letter case, and a key with characters outside Western European would
be stored as `?` and stop the server from starting.

**Looking at the data.** Your computer is not allowed through the firewall.
`Initialize-Database.ps1 -Query "select ..."` adds a rule for your address,
signs in as you, runs the statement and removes the rule.

```powershell
.\infra\scripts\Initialize-Database.ps1 -Query "select type, value from oba_user_indices"
```

**How the Basic tier coped** (measured in Azure on 2026-11-30, from the
database's own 15-second figures):

- Start-up on an empty database: Tomcat was up 45 seconds after the container
  began logging.
- One instance, idle: about 10% of the database's capacity on average, with
  a 15-second burst to about 30% each time the MBTA alerts are refreshed.
- 10 requests a second for two minutes, then 22 a second for five: none of
  7,800 failed. The second instance's start-up took the database to 99% for
  one 15-second sample; with two instances running it averaged about 30%.

Azure's portal chart shows each minute's highest 15-second figure, so it
reads 30% to 80% when the average is 10%.

**The way back to a password.** If identity sign-in ever fails and a restart
does not cure it:

```powershell
.\infra\scripts\Deploy.ps1 -AlertEmail you@example.com -Image oba-mbta-api:<tag> -DbSignIn Password
```

That lets the database accept passwords again, gives its built-in
administrator login a new random password, and gives the server that
password in a container app secret. The same tables are used. Running the
command without `-DbSignIn` returns to identity sign-in and makes the
database refuse passwords again. Both directions were run in Azure on
2026-11-30 before the server took any real traffic. On the way back the
password revision loses its database for a minute or two, until the new
revision takes over.

Not seen yet: a token renewal on a server that has been up for more than 24
hours. Not tested: Azure SQL tiers other than Basic.

## What watches the server

- **Hourly database check** (`caj-oba-mbta-dbcheck-v2`). Signs in exactly as
  the server does and reads one of its tables. It is a new process each
  time, so every hour it also shows that the identity can still get a token
  the database accepts. It prints `OBA_DB_STATUS ok` or `failed`.
- **"Schedule or database needs attention"** (`alert-oba-mbta-schedule`)
  reads that line, the daily feed check's line, and the server's own
  `oba-dbauth: ERROR` if it cannot get a token. It is meant to email once
  when a problem appears and once when it clears, separately for the
  schedule and the database. It is evaluated hourly, so a database problem
  would be reported within about one to two hours. Its query was run by hand
  against the logs; the alert itself has not yet been seen to fire for the
  database.
- **Restart, memory and scale-out alerts** on the server, and Azure's health
  alert for the database.
- **Not watched:** whether the server answers from outside. See
  "Availability test: off".
## Custom domains

| Name | App | Certificate |
| --- | --- | --- |
| `mbta.merrimackcomputer.club` | `ca-oba-mbta-api-v2` | `mc-oba-mbta-api`, to 2027-05-30 |
| `mbta-otp.merrimackcomputer.club` | `ca-oba-mbta-otp-v2` | `mc-oba-mbta-otp`, to 2027-05-30 |

Each name is a CNAME at GoDaddy to the app's generated address, with an
`asuid.<name>` TXT record holding the environment's verification ID and a
`_dnsauth.<name>` TXT record from when the certificate was issued. They are
not in the templates; they were bound by hand on 2026-11-30:

```powershell
az containerapp hostname add -g rg-oba-mbta -n <app> --hostname <name>
az containerapp env certificate create -g rg-oba-mbta -n cae-oba-mbta-v2 --hostname <name> --validation-method TXT --certificate-name <certificate>
# add the token it prints as the TXT record _dnsauth.<name>, wait for "Succeeded", then:
az containerapp hostname bind -g rg-oba-mbta -n <app> --hostname <name> --environment cae-oba-mbta-v2 --certificate <certificate>
```

Validating by TXT record let the certificates be issued before the CNAMEs
were moved, so the move had no gap. Each request gets its own token, and a
request that is not answered in time fails and has to be started again with
a new one. One that was answered 20 minutes after it was started succeeded;
two left for seven hours had failed.

`Deploy.ps1` and `Deploy-TripPlanner.ps1` read the bound domains from the
running app and pass them back, so a redeployment keeps them. For the server
that was exercised three times on 2026-11-30 (before its certificate was
bound); for the trip planner with `-WhatIf` only.

Azure renews the certificates itself. Whether that works for the trip
planner while it is asleep or Off is not known.

## Stop paying

Delete the resource group. This removes everything, including the database:

```powershell
az group delete --name rg-oba-mbta
```

## What changed on 2026-11-30

The first deployment put the Container Apps environment and a PostgreSQL
server inside a virtual network. That network cost about $22 a month by
itself (a load balancer and a public address that Azure adds to such an
environment, and a private DNS zone), and PostgreSQL about $18. Both were
replaced:

- a second environment, `cae-oba-mbta-v2`, with no virtual network, and
- Azure SQL Database on the Basic tier, about $4.90 a month,

with the database protected by sign-in instead of by the network (see
"Database"). The new side was built beside the old one, proven, given the
custom domains, and the old side was then deleted. That is why the
environment, the apps and the jobs carry `-v2` in their names: Azure cannot
rename them. Nothing was copied between the databases; the server recreated
its tables and the phone apps' keys.
## What the deployments showed

- The availability test starts before the server's first start-up has
  finished, so one false "not answering" email at first deployment is
  expected when the test is on.
- The Application Insights agent, left alone, records every database query:
  1.5 to 2 GB a day. `modules/app.bicep` turns that off.
- Requests are sampled at `telemetrySamplingPercentage` (default 10). Count
  them in queries with `sum(ItemCount)`, not `count()`.
- Azure also creates things the template does not list: an Application
  Insights "Failure Anomalies" rule with its action group (free), and a
  `NetworkWatcherRG` group (free, and not removed when `rg-oba-mbta` is
  deleted).
- The agent does record the server's downloads from `cdn.mbta.com`, so
  `enableRealtimeFetchAlert` can be set to `true`. It adds a second log alert,
  about $0.50 a month.
- Azure refuses an update of the SQL server that states a different sign-in
  mode from the one it is in. `Deploy.ps1` reads the current mode and passes
  it (`dbEntraOnlyNow`).
- The hourly database check fails if it runs before the server has created
  its tables. `Deploy.ps1` starts it only after the server answers.
- The server's memory use (working set) climbs to 1,750 to 1,810 MiB of its
  2,048 MiB within fifteen minutes of starting; the first deployment then sat
  flat at 1,880 to 1,904 MiB for 17 hours. The memory alert was at 90%
  (1,843 MiB) and fired in normal running, so on 2026-11-30 it was raised to
  95% (1,946 MiB). That leaves about 100 MiB between the alert and the limit
  at which Azure restarts the container, and the alert reads a 15-minute
  average over all instances, so it warns of a slow climb, not a sudden one.
  Superseded on 2026-12-02 by the next three points.
- **Size, since 2026-12-02: 1.25 vCPU and 2.5 GiB** (it was 1 vCPU and
  2 GiB), with the memory alert at 95% of the new limit, 2,432 MiB. At list
  prices read that day this is $98.55 for a 730-hour month against $78.84.
  The reason is memory, not CPU, which averages about a tenth of a core. By
  2026-12-02 the server had climbed to 1,980 MiB of its 2,048. Measured on
  this computer with the same image, heap setting and agent: the Java heap
  in use stays between 600 and 900 MiB, but the JVM claims more of its
  1,280 MiB allowance under load and never gives it back, and about 700 to
  900 MiB sits outside the heap (classes, compiled code, the garbage
  collector, and native memory that grows when many requests arrive at
  once). With the heap fully claimed that is about 2,200 MiB. At 2 GiB a
  heavy load got the Java process killed; the supervisor in the container
  restarted it and the server was away for about 100 seconds, which Azure's
  restart count may not show. At 2.5 GiB the same load completed with no
  failed request and peaked at 2,240 MiB.
- **Saving the app in the Azure portal rewrote its probes.** On 2026-12-02 a
  portal edit turned the readiness and start-up probes from HTTP checks of
  the API into TCP checks of port 8080. The port opens about 30 seconds
  before the server can answer, so the next change of revision sent
  requests to a server that was not ready and one of them timed out. The
  HTTP probes were put back the same day. After any portal edit, compare
  `properties.template.containers[0].probes` with `modules/app.bicep`.
- **Java metrics were on for part of 2026-12-02 and are off again**
  (`configuration.runtime.java.enableMetrics`, a portal setting that is not
  in the template). They give the JVM's memory by pool, threads and
  collections as Azure metrics, and were how the heap claimed in production
  was read. Azure runs them as an extra agent in the server plus a sidecar
  container, which lengthened start-up from about 61 to 69 to 89 seconds and
  added very roughly 70 to 100 MiB.
- **`MALLOC_ARENA_MAX=2`, since 2026-12-02** (`mallocArenaMax` in
  `main.bicep`). Under the same heavy local load, memory outside the Java
  heap levelled off at about 640 MiB with it and about 880 MiB without, at
  the same speed.
- A server whose schedule is older than the MBTA's current one logs an error
  for every live trip it does not know: about 2,500 lines an hour on
  2026-11-30, two days after a new feed. They stop with `Update-Bundle.ps1`.
## Scaling out

The server normally runs one instance and may run two (`apiMaxReplicas`).
Azure adds the second while the server receives more than 15 requests a
second (`scaleOutRequestsPerSecond`; counted over the past 15 seconds) and
removes it about five minutes after traffic drops. A second instance costs
about 14 cents an hour while it exists (11 before the container was enlarged
on 2026-12-02). `alert-oba-mbta-scaled-out` emails
when more than one instance is running, and again when it is back to one.

Tested in Azure on 2026-11-29 with 22 requests a second for seven minutes,
on the first deployment (PostgreSQL):

- The second instance was created 14 seconds after the load began and took
  traffic about 85 seconds later. None of 9,240 requests failed.
- The second instance was removed about five minutes after the load stopped.

And again on 2026-11-30 for five minutes on Azure SQL: the second instance
was running within about 100 seconds, none of 6,600 requests failed, and the
database's figures are under "How the Basic tier coped".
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
"the server is not answering". What remains is listed under "What watches the
server".

To switch both back on:

```powershell
$rg = az group show --name rg-oba-mbta --query id -o tsv
az resource update --ids "$rg/providers/Microsoft.Insights/webtests/avail-oba-mbta-api" --api-version 2022-06-15 --set properties.Enabled=true
az resource update --ids "$rg/providers/Microsoft.Insights/metricAlerts/alert-oba-mbta-not-answering" --api-version 2018-03-01 --set properties.enabled=true
```

and change the default of `enableAvailabilityTest` in `main.bicep` to `true`,
or the next template deployment turns them off again.

## Secrets

None are stored here, and in normal running none exists for the database:
the server holds no password and the database accepts none. The one secret in
the container app is the Application Insights connection string, which the
template reads from Application Insights itself.

Only with `-DbSignIn Password` does `Deploy.ps1` generate a database password,
in memory, and pass it to Azure through temporary files that it deletes. It
then exists in the database server and in the container app's secret
`jdbc-password`, until `Deploy.ps1` is run without `-DbSignIn`.

The Maglev test app has one secret of its own, `maglev-protected-api-key`,
generated in memory by `Deploy-MaglevTest.ps1` at each deployment and passed
to Azure the same way. Nothing uses it; Maglev only refuses to start without
one. To read it: `az containerapp secret show -g rg-oba-mbta -n
ca-oba-mbta-maglev-test --secret-name maglev-protected-api-key`.

While Maglev runs beside the server, the server's app holds a secret of the
same name, generated by `Set-MaglevSplit.ps1` each time it starts a Maglev
revision. That one is passed to `az containerapp secret set` as an argument,
so it is briefly visible to other programs on the computer that runs the
script. It is not in the template, so the next `Deploy.ps1` should remove it;
that has not been tried.