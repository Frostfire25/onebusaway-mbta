# Azure deployment

OneBusAway for the MBTA on Azure Container Apps, served by
[Maglev](https://github.com/OneBusAway/maglev), the OneBusAway project's API
server written in Go. Everything is described in Bicep templates; the scripts
only order the steps.

**Status: running** in resource group `rg-oba-mbta` in `centralus`, at
`https://mbta.merrimackcomputer.club`. These resources are billed, about
$2.75 a day (prices read 2026-12-05: the server $2.59, the registry 16
cents), plus the trip planner while it is awake, until the group is deleted.

**The server is 1 vCPU and 2 GiB, with one replica normally and up to two.**
That is set in `main.bicep` (`containerCpu`, `containerMemory`,
`apiMaxReplicas`) and nowhere else. `maglev-test.bicep` is a separate test
app, stopped and not in use; other sizes on this page are measurements from
tests and say so.

Until 2026-12-05 the server was the project's Java server with an Azure SQL
database. That day Maglev took over, the Java revision was stopped and the
database was deleted. See "The Java server, retired" at the end.

## Files

| File | What it does | Checked how |
| --- | --- | --- |
| `main.bicep` | Registry, monitoring, Container Apps environment, budget alert. Where the server's size and replica count are set. | Deployed on 2026-12-24 over what existed. |
| `modules/app.bicep` | The API server, the feed check, the availability test and the alerts. | Deployed on 2026-12-24 over what existed. The running revision has the start-up probe and the scale rule as written here. |
| `maglev/Dockerfile`, `maglev/config.json` | Server image: Maglev set to fetch the MBTA's feed by itself, with the SQLite database of the feed current at build time. The route short-name rule is in `config.json`. | Built in the registry and running since 2026-12-24. The same recipe was built and run on this computer the evening before. |
| `scripts/Build-MaglevImage.ps1` | Builds Maglev from the pinned commit of the fork, then that image. Pushes nothing. | Run on this computer on 2026-12-23, and with `-Registry` on 2026-12-24 for the image now running. `-MaglevImage` has not been run. |
| `scripts/Deploy.ps1` | Runs the deployment in order, and moves a running server to a new image. `-WhatIf` creates nothing. | Run for real on 2026-12-24 against the running server, from single-revision mode, with `-Image`, `-BudgetAmount 0` and `-NoSwitch`, and with `-WhatIf`. Not yet run: building the image itself (with or without `-BuildInRegistry`), `-ExtraApiKeys`, and a first deployment into an empty group. |
| `scripts/Switch-Revision.ps1` | Checks a revision of the server on its own address, then gives it all traffic and stops the others. Also the way back to an earlier revision. | Run on 2026-12-24 with `-Revision` for the new revision; `-Status` run. Going back with `-Revision` has not been run, but that night a stopped revision of the earlier image was started by hand with no traffic, answered after 55 seconds, and was stopped again. |
| `scripts/feed-check.sh` | Asks the server which feed it holds, compares it with the MBTA's, and prints the status line that the schedule alert reads. Runs every six hours in Azure, in the server image's shell. | Run in the image on this computer against a current server, a server on an old feed, and with the server or the feed unreachable. Ran in Azure on 2026-12-24. |
| `scripts/Common.ps1` | Helpers shared by the scripts. | Used by the deployment. |
| `otp.bicep` | The trip planner (OpenTripPlanner) as a separate container app. References the environment, registry and identity without changing them. | Deployed. |
| `otp/Dockerfile`, `otp/otp-config.json` | Trip planner image with the MBTA graph built in. | Built, pushed and running. |
| `scripts/Build-TripPlannerImage.ps1` | Downloads the schedule and street data and builds that image. Pushes nothing. | Run as part of the first deployment, except the street-data step, whose commands were run by hand first and then copied in. |
| `scripts/Deploy-TripPlanner.ps1` | Builds, pushes and deploys the trip planner. `-WhatIf` creates nothing. | Run for real, the last time with `-Image`. Its carrying-over of bound domains on a redeployment has been checked with `-WhatIf` only. |
| `scripts/Set-TripPlanner.ps1` | Shows whether the trip planner is awake, asleep or off; turns it off and on. | Showing the state was run against the current app. Off and On were run against the first one, before the app was renamed. |
| `scripts/Test-TripPlanner.ps1` | Plans one trip with the query the iPhone app sends. | Run against the one in Azure. |
| `maglev-test.bicep` | **Not the server.** The stopped test app: a first trial of Maglev as a separate container app with its own identity. References the environment and registry without changing them. | Deployed on 2026-12-02 at 0.75 vCPU and 1.5 GiB with one replica at most, and stopped on 2026-12-03. Its defaults were raised on 2026-12-05 to the server's base (1 vCPU, 2 GiB, up to 2 replicas); that has been checked with `-WhatIf` only. |
| `scripts/Deploy-MaglevTest.ps1` | Builds, pushes and deploys the Maglev test; `-Remove` deletes it. `-WhatIf` creates nothing. | Run for real on 2026-12-02: with and without `-Image`, with `-SleepAfterSeconds`, and `-Remove`. `-MinReplicas 1` and `-MaxReplicas` have not been run. |
| `scripts/Set-MaglevTest.ps1` | Shows whether the Maglev test is awake, asleep or off; turns it off and on. | Showing the state was run. Off and On have not been run. |

## See what would change

```powershell
.\infra\scripts\Deploy.ps1 -WhatIf
```

## Deploy

Needs the Azure CLI signed in (`az login`) and Docker Desktop running. With
`-BuildInRegistry` the image is built in the registry and Docker is not
needed.

```powershell
.\infra\scripts\Deploy.ps1 -AlertEmail you@example.com   # the first time
.\infra\scripts\Deploy.ps1                               # afterwards
```

It prints the server address and a link that adds the server to the
OneBusAway phone app. Later runs read the alert address from the deployment.

It can be run again on what exists, and that is also how the server moves to
a new schedule (next section). It keeps the custom domain, the API keys and
the shares of traffic. `-Image oba-mbta-maglev:<tag>` skips the build and
uses an image that is already in the registry and on this computer.

The budget's start date is the first of the current month. A rerun in a
later month may be refused for that reason; `-BudgetAmount 0` leaves the
existing budget alone, and the run of 2026-12-05 used it.

## When the MBTA publishes a new schedule

Nothing to do. Since 2026-12-24 the server fetches the MBTA's feed by
itself: Maglev downloads it at every start and then every 24 hours, counted
from that start, and loads it while it goes on answering if it has changed.
How that behaves, what was measured, and what it does not guard against are
in [docs/maglev-self-updating-schedule.md](../docs/maglev-self-updating-schedule.md).

- **When.** Each replica reloads at the time of day it last started, not at a
  set hour. A feed the MBTA publishes is in use within 24 hours.
- **How you know it happened.** No email is sent for an update. To see which
  feed the server holds and when it loaded it:

  ```powershell
  (Invoke-RestMethod https://mbta.merrimackcomputer.club/healthz?verbose=true).dataFreshness
  ```

  `staticGtfsHash` is the SHA-256 of the feed file, and `staticGtfsLastUpdated`
  is when the server loaded it. The feed check prints the same every six
  hours (see "What watches the server").
- **When it fails.** The server keeps the timetable it has and tries again
  24 hours later. The "schedule needs attention" alert emails once the server
  has gone 36 hours without taking a feed it should have. Then run
  `Deploy.ps1`, which builds an image with the current feed in it.

## Deploying a new image

Run this after changing anything in `infra/maglev` or the Maglev commit, or
when the alert says the server has stopped updating itself. Needs Docker
Desktop running:

```powershell
.\infra\scripts\Deploy.ps1
```

What happens, and why it is safe to run while riders are using the server:

1. Maglev is built from the commit pinned in `Build-MaglevImage.ps1`, the
   server image is built on it with the MBTA's current feed imported, and the
   image is pushed.
2. The template starts a **new revision** of the server beside the one that
   is serving. The app is in multiple-revision mode and every share of
   traffic is held by name, so the new revision gets no requests.
3. `Switch-Revision.ps1` waits until it is healthy, checks that it answers
   with the MBTA on an address of its own
   (`https://ca-oba-mbta-api-v2---maglev.<environment domain>`), and only
   then gives it 100% and stops the previous revision. If a step fails,
   traffic is as it was.
4. The feed check is run once, so the alert reads the new revision.

`-NoSwitch` stops after step 2, to look at the new revision on its own
address first; `Switch-Revision.ps1 -Revision <name>` then does step 3.

`-BuildInRegistry` builds both images in the container registry, as registry
tasks, and nothing on this computer: no Docker Desktop is needed. It costs a
few cents and took about six minutes on 2026-12-24 (three for Maglev, which
is then kept, and two and a half for the server image). The image running
since that day was built this way, by `Build-MaglevImage.ps1 -Registry`,
because Docker Desktop had been closed on the PC that night.

**Changing the server in the portal.** In multiple-revision mode, "Create
new revision" starts a revision that gets no requests: give it traffic under
"Revision management", or with `Switch-Revision.ps1 -Revision <name>`, which
checks it first. In single-revision mode Azure gives a new revision
everything once its `/healthz` answers. Anything set in the portal and not in
the template is undone by the next `Deploy.ps1`. If the app is in
single-revision mode when `Deploy.ps1` starts, it first puts it in
multiple-revision mode and gives the serving revision all traffic by name.

**To go back** to the revision before:

```powershell
.\infra\scripts\Switch-Revision.ps1 -Status                 # what is serving, and the three before it
.\infra\scripts\Switch-Revision.ps1 -Revision <earlier one>  # start it, check it, give it everything
```

A stopped revision costs nothing and keeps its image and settings. An
earlier revision starts with the timetable in its own image and, if it is a
self-updating one, then loads the current feed.

Image tags look like `feed-20261222T232227Z-b16df09-76773446`: the
publication time of the feed imported at build time, the Maglev commit, then
a fingerprint of `infra/maglev`. A running server may have moved on from the
feed its tag names. To move to another Maglev commit, change `MaglevCommit`
in `Build-MaglevImage.ps1`.
## The server

- **Container:** 1 vCPU and 2 GiB (`containerCpu`, `containerMemory` in
  `main.bicep`). At this size `vehicles-for-agency/1`, which a monitor calls
  every two minutes, took 2.0 to 2.8 seconds late in the evening (about 325
  vehicles) and 5.1 to 5.4 seconds on a Saturday afternoon (530 vehicles). A
  weekday rush hour has not been measured. Why not smaller: Maglev drops any
  answer that takes over ten seconds to produce, and in tests on smaller
  containers that call took over eight seconds or got no answer. Riders'
  own requests were answered at half this size.
- **Replicas:** 1 to 2 (`apiMaxReplicas` in `main.bicep`). One normally, and
  a second while memory use is above 95% of the container's
  (`scaleOutMemoryPercent`). The
  owner set this in the portal on 2026-12-05. Maglev used about 11% of its
  memory that day, so the rule is a safeguard that is not expected to act.
  If a second replica ever starts, it has its own copy of everything kept in
  the container: a problem report sent from the phone app reaches only one
  of them, and the two poll the MBTA separately, so they can give slightly
  different predictions for up to 30 seconds. Each also updates its
  timetable on its own clock, so for up to a day after the MBTA publishes
  one can hold the new feed and the other the old. It costs about 11 cents an
  hour while it exists, and `alert-oba-mbta-scaled-out` emails. Two
  replicas have not been seen running.
- **Data:** the schedule is a SQLite file in the container. The image
  carries one built from the feed that was current when it was built, and
  the server replaces it when the MBTA publishes. A replica that starts
  after the MBTA has published loads the new feed before it answers, which
  takes minutes, not seconds. There is no database. Problem
  reports sent from the phone app are stored in the container and are lost
  when it is replaced.
- **Keys:** the secret `maglev-api-keys` on the app holds every key the
  server accepts, separated by commas. `Deploy.ps1` reads it back from the
  app and passes it in again. On a first deployment it holds the two phone
  app keys from `maglev/config.json`; add others once with
  `Deploy.ps1 -ExtraApiKeys <key>,<key>`. Keys that are not public are in
  the secret only.
- **Identity:** `id-oba-mbta-app`, which may pull images and nothing else.
- **Revisions:** the template sets multiple-revision mode with every share
  of traffic held by name. See "Changing the server in the portal" above.
- **Probes:** a port check for start-up, which gives a start ten minutes, `/healthz` for readiness, and a port check for liveness.
- **Open without a key:** `/healthz`, a welcome page at `/`, and `/metrics`
  (request counts and timings; no keys and nothing about who asked). Maglev
  has no setting to turn these off.
- **Not sent anywhere:** Maglev does not report to Application Insights.
  Its request log is in the Log Analytics workspace
  (`ContainerAppConsoleLogs_CL`): path, status and time for each request.

What it does differently from the Java server it replaced, measured against
it in December 2026:

- Trips the MBTA adds on the day ("ADDED") are not listed.
- Alerts are attached to the stop, not to each arrival.
- Answers are marked reusable for 30 seconds.
- The map lists every stop in view; the Java server cut the list short.
- It predicted more subway arrivals, and on 2026-12-04, with the Green Line
  suspended downtown, it listed no trains there where the Java server, on an
  older schedule, listed 34 that were not running.

Since 2026-12-24, when the server moved from Maglev's build of 2 December
to its `main` of 23 December:

- An alert the MBTA ties to a route and a stop together is listed on that
  route's arrivals at the stop, no longer on the stop itself. **At a stop
  with no arrivals coming, such an alert is not shown at all**, as with the
  Java server. On 2026-12-23 that was 8 of 43 boarding stops named by an
  alert, all at Alewife's bus bays and at Symphony late in the evening. It matters most in a closure: the Green Line is closed downtown on
  9 to 10 and 16 to 24 January 2027, and the closed platforms would then
  show neither trains nor the alert that explains why. Not fixed.
- A trip the MBTA has cancelled carries its scheduled stops in its status.
  Without them the iPhone app (26.4.0) closed when it opened such a stop.
  This is one of the two commits in the fork.

Maglev is pre-release software with no versioned release since February
2026, which is why the image is built from one pinned commit.

## Route short names

The phone apps label a route by its short name, and where a route has none
they show the kind of vehicle ("Subway", "Rail", "Ferry"). The MBTA's feed
leaves the short name empty for 27 routes: Red, Orange, Blue and Mattapan,
the commuter rail lines, the ferries, and the CapeFLYER.

Maglev fills them in each time it loads a feed, so the names survive every
update. The rule is the `route-short-name-fallback` setting in
`maglev/config.json`:

- a route with no short name gets its long name, without a final " Line" or
  " Service": "Orange", "Fitchburg", "Framingham/Worcester";
- a route that already has a short name is never touched (Green Line B, C, D
  and E stay "B", "C", "D", "E").

The setting is not in upstream Maglev. It is one commit in the fork
`Frostfire25/maglev`, which is why the image is built from that fork
(`MaglevCommit` in `Build-MaglevImage.ps1`). Until 2026-12-24 a script,
`infra/image/route_short_names.py`, rewrote the feed before it was imported;
it is in the repository's history. On the feed of 2026-12-22 the setting gave
all 398 routes the name the script gave.

Without the setting Maglev returns an empty `routeShortName` for these
routes. `routeLongName` is unchanged.

The trip planner has its own copy of the schedule and is not changed by this.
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

**Stopped by the owner on 2026-12-03 and not in use.** It was the first
trial of Maglev in Azure, on an address of its own, before the server itself
moved to Maglev. The app, its identity and its template are still there;
`Deploy-MaglevTest.ps1 -Remove` deletes them. What follows describes it as
it ran.

This section is about the test app only. The server the phones use is sized
in `main.bicep`: 1 vCPU, 2 GiB, 1 to 2 replicas. See "The server".

[Maglev](https://github.com/OneBusAway/maglev) is the OneBusAway project's
rewrite of the API server in Go. It ran here as a second, separate server
for trying on a phone: container app `ca-oba-mbta-maglev-test`, on the
address Azure generates for it. The server the phones use was not involved,
and nothing was routed to it unless a phone was pointed at it.

**Size.** The template's defaults are now the server's base: 1 vCPU and
2 GiB, and up to 2 replicas (none while idle). They were raised on
2026-12-05 and have not been deployed. The app that exists in Azure,
stopped, was last deployed on 2026-12-02 at 0.75 vCPU and 1.5 GiB with one
replica at most, and keeps that until `Deploy-MaglevTest.ps1` is run again.
It began that day at 0.5 vCPU and 1 GiB. The measurements below were taken
at those two smaller sizes and are marked. `-Cpu` and `-MaxReplicas` choose
another size.

```powershell
.\infra\scripts\Deploy-MaglevTest.ps1 -WhatIf   # shows what would change
.\infra\scripts\Deploy-MaglevTest.ps1           # build from the newest feed, push, deploy
.\infra\scripts\Set-MaglevTest.ps1              # Awake, Asleep or Off
.\infra\scripts\Set-MaglevTest.ps1 -State Off   # nothing can wake it, nothing is billed
.\infra\scripts\Deploy-MaglevTest.ps1 -Remove   # delete the app and its identity
```

The deployment prints the address and a link that adds it to the iPhone app
as a region called "Maglev trial MBTA".

**What was in it.** The image as it was built then: the published Maglev
build, unchanged, pinned by commit and digest, plus three things: the MBTA
feed with short names added by a script, the SQLite database Maglev built
from that feed, and `maglev/config.json`. `Deploy-MaglevTest.ps1` would now
build the server's self-updating image instead (see "The server"), which
has not been tried for the test app. Maglev
finds the database already matches the feed and starts in seconds. It needs
`cdn.mbta.com` for live data only, not to start.

- **Database:** the SQLite file in the image.
- **Identity:** its own, `id-oba-mbta-maglev-test`, which may pull images
  and nothing else. When it was made, the other apps' identity could sign
  in to the Java server's database, and a test of new software should not
  have been able to.
- **Keys:** the same two app keys the server accepts. Maglev also insists on
  a "protected" key, which guards the listing of problem reports; each
  deployment generates a new one into the app's secret
  `maglev-protected-api-key`.
- **Schedule:** the feed in the image. To move to a newer feed, or a newer
  Maglev (change the pin in `maglev/Dockerfile`), run `Deploy-MaglevTest.ps1`
  again. Nothing emails when its feed is out of date: the feed check
  speaks for the server only.

**Cost** (prices read 2026-12-05). Nothing while stopped or asleep. At the
template's size, 1 vCPU and 2 GiB, about 10.8 cents an hour for each replica
that is awake, and it stays awake for an hour after the last request
(`-SleepAfterSeconds`; ten minutes at first, lengthened the same day because
every pause then cost the phone a 50-second wait). Kept awake all month
(`-MinReplicas 1`) one replica would be about $78.80. A second replica
starts only while more than 50 requests are in progress at once, and doubles
the rate while it exists.

As it ran: 5.4 cents an hour at 0.5 vCPU and 1 GiB, then 8.1 cents at 0.75
vCPU and 1.5 GiB. Nothing the iPhone app does needed the step up: memory and
processor use at rest were far below the smallest size. What the step
changed is under "Measured" and "Known differences".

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


## What watches the server

- **Feed check** (`caj-oba-mbta-feedcheck-v2`, every six hours). Asks the
  running server which feed it holds, downloads the MBTA's current feed, and
  prints one `OBA_FEED_STATUS` line: whether the two are the same, how long
  the server has gone without taking a feed it should have, and how many days
  its timetable has left.
- **"Schedule needs attention"** (`alert-oba-mbta-schedule`) reads the newest
  line. It emails once when a problem appears and once when it clears:
  - the server has gone more than 36 hours without taking the MBTA's current
    feed. A server whose daily update works never passes about 24. If the
    MBTA publishes again inside those 36 hours the count starts again, so a
    run of daily publications can delay this email;
  - the server's timetable ends in fewer than 14 days
    (`scheduleEndsAlertDays` in `main.bicep`). The MBTA has published a
    season's feed as little as nine days before the last one ended, so this
    can email around a change of season with nothing wrong; the email says
    whether the server holds the MBTA's current feed;
  - the check got no answer from the server, or could not download the feed;
  - the check has printed nothing for 18 hours.
- **Not covered by it:** a feed that loads but is wrong. Maglev accepts any
  feed it can read; in a test it took one holding 200 trips and reported
  itself healthy.
- **Restart alert** and **memory alert** on the server. The memory alert
  fires at 90% of the container's 2 GiB by Azure's working-set figure, read
  for each revision by itself. Maglev rests at about 150 to 200 MiB by that
  figure, which does not count the cached database file.
- **Scale-out alert** (`alert-oba-mbta-scaled-out`) emails when more than
  one replica is running. It also fires for a few minutes when Azure
  replaces a replica and the old and new one overlap, as on 2026-12-05.
- **Not watched:** whether the server answers from outside, except by the
  feed check every six hours. See "Availability test: off".## Custom domains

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
bound) and on 2026-12-05 with the certificate bound; for the trip planner with `-WhatIf` only.

Azure renews the certificates itself. Whether that works for the trip
planner while it is asleep or Off is not known.


## Stop paying

Delete the resource group. This removes everything:

```powershell
az group delete --name rg-oba-mbta
```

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

None are stored here. The server's app holds two, both passed to Azure
through temporary files that `Deploy.ps1` deletes:

- `maglev-api-keys`: the API keys the server accepts. See "The server".
- `maglev-protected-api-key`: Maglev refuses to start without one; it guards
  the listing of problem reports and nothing uses it. Generated on the first
  deployment and kept after that.

To read one: `az containerapp secret show -g rg-oba-mbta -n
ca-oba-mbta-api-v2 --secret-name maglev-api-keys`.

The Maglev test app has a `maglev-protected-api-key` of its own, generated by
`Deploy-MaglevTest.ps1` at each deployment.

## The Java server, retired

Until 2026-12-05 this deployment ran the OneBusAway project's Java server
(2.7.3) with an Azure SQL database. Maglev was given 10% of its traffic on
2026-12-02 and all of it on 2026-12-05, after which, the same day:

- the Java revision `ca-oba-mbta-api-v2--m20261202190718` was stopped. It is
  still listed, but it cannot run again: its database is gone;
- the Azure SQL server (`sql-oba-<suffix>`) was deleted with its database
  and backups. It held the server's three API keys and a cached copy of the
  MBTA's alerts, and nothing else: no problem reports had been filed;
- the hourly database check job and the database health alert were deleted.

Still there from that time: the Java images in the registry (repository
`oba-mbta-api`), and Application Insights (`appi-oba-mbta`), which holds the
Java server's last 30 days of requests and which the availability test
belongs to.

The template, scripts and image recipe for the Java server, and this
README's account of it (the database and its sign-in, scaling out, the
subway live-data fix, what the deployments showed), are in the repository's
history at commit `7d97bce`. Going back would mean deploying from that
commit, which creates a new database; its API keys would have to be created
again. That has not been tried.
