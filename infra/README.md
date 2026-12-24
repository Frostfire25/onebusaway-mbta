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
| `main.bicep` | Registry, monitoring, Container Apps environment, budget alert. Where the server's size and replica count are set. | Deployed on 2026-12-05 over what existed. |
| `modules/app.bicep` | The API server, the daily feed check, the availability test and the alerts. | Deployed on 2026-12-05 over what existed. The scale rule was set in the portal later that day and then written here; a what-if against the running server shows no difference in it. |
| `maglev/Dockerfile`, `maglev/config.json` | Server image: the published Maglev build, pinned by commit and digest, with the feed (short names added) and the SQLite database built from it. | Built, pushed and running. |
| `image/route_short_names.py` | Gives a short name to the routes the MBTA publishes without one. The rule is in this file and nowhere else. | Run in every image build since 2026-11-30; the build fails if a new name clashes with another route's. |
| `scripts/Build-MaglevImage.ps1` | Downloads the feed and builds that image. Pushes nothing. | Run, also with `-FeedUrl` and `-FeedLastModified` for an archived feed. The `-MaglevImage` option has not been run. |
| `scripts/Deploy.ps1` | Runs the deployment in order, and moves a running server to a new feed. `-WhatIf` creates nothing. | Run for real on 2026-12-05 against the running server, with `-Image` and `-BudgetAmount 0`, and with `-WhatIf`. Not yet run: building the image itself, `-ExtraApiKeys`, and a first deployment into an empty group. |
| `scripts/Switch-Revision.ps1` | Checks a revision of the server on its own address, then gives it all traffic and stops the others. Also the way back to an earlier revision. | Run by `Deploy.ps1` on 2026-12-05; `-Status` run. Going back to a stopped revision with `-Revision` has not been run. |
| `scripts/feed-check.sh` | Prints the status line that the schedule alert reads. Runs daily in Azure, in the server image's shell. | Ran in Azure on 2026-12-05. |
| `scripts/Common.ps1` | Helpers shared by the scripts. | Used by the deployment. |
| `otp.bicep` | The trip planner (OpenTripPlanner) as a separate container app. References the environment, registry and identity without changing them. | Deployed. |
| `otp/Dockerfile`, `otp/otp-config.json`, `otp/router-config.json` | Trip planner image with the MBTA graph built in. `router-config.json` names the bike share feed the trip planner reads while it runs. The Dockerfile's first stage, without a graph, is also built on its own as `oba-mbta-otp-base`. | Built, pushed and running. |
| `scripts/Build-TripPlannerImage.ps1` | On this computer: downloads the schedule and street data, names the routes without a short name, and builds that image; with `-GraphFromImage`, reuses the graph of an earlier image instead. Pushes nothing. | The full build ran on 2026-12-23, before the short-name step was added to it; that step has not been run from this script. `-GraphFromImage` was run on 2026-12-03. |
| `scripts/TripPlannerRecipe.ps1` | Works out the recipe, the last part of every trip planner image tag. | Used by the scripts above and below. |
| `otp-refresh.bicep`, `otp-refresh/Dockerfile`, `otp-refresh/refresh.py` | The daily schedule refresh: a job that puts the trip planner on the MBTA's newest feed, its identity, and its alert. See "Daily schedule refresh". | Deployed on 2026-12-24 and run six times by hand that night. |
| `otp-refresh/test_refresh.py` | Checks of the job's decisions that need no network: `python -m unittest discover infra/otp-refresh`. | Passes. |
| `scripts/Deploy-TripPlannerRefresh.ps1` | Builds the job's images in the registry (no Docker needed) and deploys `otp-refresh.bicep`. `-WhatIf` creates nothing; `-NoSchedule` leaves the job to be started by hand. | Run for real on 2026-12-24, with and without `-NoSchedule`, and with `-WhatIf`. |
| `scripts/Start-TripPlannerRefresh.ps1` | Runs the job now and shows what it did; `-Force`, `-Measure`, `-RehearsePutBack`, and `-Show` for an earlier run. | All run on 2026-12-24 except `-Force` by itself, which `-RehearsePutBack` includes. |
| `scripts/Deploy-TripPlanner.ps1` | Builds, pushes and deploys the trip planner. `-WhatIf` creates nothing. | Run for real, the last time on 2026-12-03 with `-Image`; the bound domain and its certificate were carried over. |
| `scripts/Set-TripPlanner.ps1` | Shows whether the trip planner is awake, asleep or off; turns it off and on. | Showing the state was run against the current app. Off and On were run against the first one, before the app was renamed. |
| `scripts/Test-TripPlanner.ps1` | Plans one trip with the query the iPhone app sends, in any of the app's modes, or lists bike share stations as the app's map does. | Run against the one in Azure. |
| `scripts/Get-TripPlannerWakes.ps1` | Lists the trip planner's recent wakes from Azure's logs, with how long Azure and the trip planner each took. Wakes nothing. | Run on 2026-12-03. |
| `maglev-test.bicep` | **Not the server.** The stopped test app: a first trial of Maglev as a separate container app with its own identity. References the environment and registry without changing them. | Deployed on 2026-12-02 at 0.75 vCPU and 1.5 GiB with one replica at most, and stopped on 2026-12-03. Its defaults were raised on 2026-12-05 to the server's base (1 vCPU, 2 GiB, up to 2 replicas); that has been checked with `-WhatIf` only. |
| `scripts/Deploy-MaglevTest.ps1` | Builds, pushes and deploys the Maglev test; `-Remove` deletes it. `-WhatIf` creates nothing. | Run for real on 2026-12-02: with and without `-Image`, with `-SleepAfterSeconds`, and `-Remove`. `-MinReplicas 1` and `-MaxReplicas` have not been run. |
| `scripts/Set-MaglevTest.ps1` | Shows whether the Maglev test is awake, asleep or off; turns it off and on. | Showing the state was run. Off and On have not been run. |

## See what would change

```powershell
.\infra\scripts\Deploy.ps1 -WhatIf
```

## Deploy

Needs the Azure CLI signed in (`az login`) and Docker Desktop running.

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

## When the MBTA publishes a new schedule, or the image recipe changes

The "schedule needs attention" alert emails when a new feed is published.
Then, or after changing anything in `infra/maglev` or the short-name rule,
with Docker Desktop running:

```powershell
.\infra\scripts\Deploy.ps1
```

What happens, and why it is safe to run while riders are using the server:

1. The image is built from the MBTA's current feed and pushed.
2. The template starts a **new revision** of the server beside the one that
   is serving. The app is in multiple-revision mode and every share of
   traffic is held by name, so the new revision gets no requests.
3. `Switch-Revision.ps1` waits until it is healthy, checks that it answers
   with the MBTA on an address of its own
   (`https://ca-oba-mbta-api-v2---maglev.<environment domain>`), and only
   then gives it 100% and stops the previous revision. If a step fails,
   traffic is as it was.
4. The feed check is run once, so the alert clears.

On 2026-12-05 this took three and a half minutes with an image already
built, and a request to the server every five seconds through it all was
answered every time.

**If the app is in single-revision mode** when `Deploy.ps1` starts, it first
puts it in multiple-revision mode and gives the serving revision all traffic
by name. The app was switched to single-revision mode in the portal on
2026-12-05, after the run above, so the next run will take this path, which
has not been run with this script. When the mode was changed the same way on
2026-12-02, Azure replaced the server's replica (the old one served until
the new one was ready, three minutes for the Java server) and no request
failed.

**Changing the server in the portal.** In multiple-revision mode, "Create
new revision" starts a revision that gets no requests: give it traffic under
"Revision management", or with `Switch-Revision.ps1 -Revision <name>`, which
checks it first. In single-revision mode Azure gives a new revision
everything once its `/healthz` answers. Anything set in the portal and not in
the template is undone by the next `Deploy.ps1`.

**To go back** to the revision before:

```powershell
.\infra\scripts\Switch-Revision.ps1 -Status                 # what is serving, and the three before it
.\infra\scripts\Switch-Revision.ps1 -Revision <earlier one>  # start it, check it, give it everything
```

A stopped revision costs nothing and keeps its image and settings. Starting
one again has not been tried with this script; Maglev takes about 20 to 30
seconds to start.

Image tags look like `feed-20261203T210112Z-0772fd4-e7f1385f`: the feed's
publication time, the Maglev commit, then a fingerprint of `infra/maglev`
and the short-name rule. To move to a newer Maglev, change the pin (commit
tag and digest) in `maglev/Dockerfile`.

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
  different predictions for up to 30 seconds. It costs about 11 cents an
  hour while it exists, and `alert-oba-mbta-scaled-out` emails. Two
  replicas have not been seen running.
- **Data:** the schedule is a SQLite file inside the image. There is no
  database. Problem reports sent from the phone app are stored in the
  container and are lost when it is replaced.
- **Keys:** the secret `maglev-api-keys` on the app holds every key the
  server accepts, separated by commas. `Deploy.ps1` reads it back from the
  app and passes it in again. On a first deployment it holds the two phone
  app keys from `maglev/config.json`; add others once with
  `Deploy.ps1 -ExtraApiKeys <key>,<key>`. Keys that are not public are in
  the secret only.
- **Identity:** `id-oba-mbta-app`, which may pull images and nothing else.
- **Revisions:** the template sets multiple-revision mode with every share
  of traffic held by name. See "Changing the server in the portal" above.
- **Probes:** `/healthz` for readiness, a port check for liveness.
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

Maglev is pre-release software with no versioned release since February
2026, which is why the image pins one commit by digest.

## Route short names

The phone apps label a route by its short name, and where a route has none
they show the kind of vehicle ("Subway", "Rail", "Ferry"). The MBTA's feed
leaves the short name empty for 27 routes: Red, Orange, Blue and Mattapan,
the commuter rail lines, the ferries, and the CapeFLYER.

`image/route_short_names.py` fills them in before the schedule is imported into the
server image, so no fork of OneBusAway or Maglev is involved:

- the long name without a final " Line" or " Service": "Orange",
  "Fitchburg", "Framingham/Worcester", "Foxboro Event";
- ferries keep their whole name: "Lynn Ferry";
- a route that already has a short name is never touched (Green Line B, C, D
  and E stay "B", "C", "D", "E").

To change the names, edit `short_name_for()` or add a route to `OVERRIDES` in
that file and run `Deploy.ps1`. To see what a feed would get without
changing anything:

```powershell
python infra\image\route_short_names.py infra\maglev\mbta_gtfs.zip --check
```

Without it Maglev returns an empty `routeShortName` for these routes.
`routeLongName` is unchanged.

The trip planner has its own copy of the schedule. The same file names its
routes too, in the daily refresh job and in `Build-TripPlannerImage.ps1`, so
the two show the same names. Before 2026-12-24 its subway, commuter rail and
ferry legs had none.

## Trip planner (test)

OpenTripPlanner 2.10.0 in its own container app, `ca-oba-mbta-otp-v2`, 1 vCPU
and 2 GiB, at `https://mbta-otp.merrimackcomputer.club`. It plans transit,
walking and, since 2026-12-03, Bluebikes bike share. The iPhone app
(26.4.0 and later) uses it when the region is added with
`otp-graphql-url=https://mbta-otp.merrimackcomputer.club/otp`. It may run up
to 2 replicas; that was set in the portal on 2026-12-03 and `otp.bicep` now
says the same.

It is billed only while a replica is running: about $0.11 an hour at the
prices read on 2026-11-27 (the same on 2026-12-03). With no requests for ten
minutes it goes to sleep (zero replicas, nothing billed) and the next request
wakes it. The app gives up after 60 seconds, so if the first trip plan fails,
try again. What a wake consists of, from Azure's logs for 2026-12-02 and -03
(`Get-TripPlannerWakes.ps1` lists the first two parts for every wake):

| Part | Usual | Slow case |
| --- | --- | --- |
| Azure places and starts the container | 17 to 25 s | about 40 s: 4 of 26 wakes before bike share, 2 of 4 after |
| The trip planner loads (first log line to web server running) | 13 to 17 s: 15.7 s on average over 26 wakes before bike share, 16.0 s over 4 after | |
| Azure sees it ready and passes the waiting request on; first plan | 6 to 16 s | |

Whole wakes timed from this computer: 50 s (2026-11-29), 41 s (2026-11-30)
and 35 s (2026-12-03) before bike share; with bike share on 2026-12-03, 44 s
and 52 s when Azure started the container at its usual speed, 64 s and 66 s
when it took the slow path. Those are too few to say whether the whole wake
changed; the part the trip planner itself controls did not.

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
.\infra\scripts\Deploy-TripPlanner.ps1 -GraphFromImage oba-mbta-otp:<tag>   # new configuration, same schedule
.\infra\scripts\Deploy-TripPlanner.ps1 -Image oba-mbta-otp:<tag>            # go back to an image in the registry
```

- The graph holds the schedule that was current when the image was built.
  After the schedule's end date the planner finds no transit. That happened
  from 2026-12-13 to 2026-12-23: the image held the feed of 2026-11-27, which
  ended on 2026-12-12, and nothing rebuilt it. Since 2026-12-24 the daily
  refresh job does; see "Daily schedule refresh" below.
- Transit is planned from the schedule only. Live delays are not fed to it.
- Street data covers Massachusetts and Rhode Island inside the box
  `-71.95,41.50,-70.15,42.90`, as downloaded on 2026-11-29. Building the
  graph takes about six minutes on this computer, with a 6 GB Java heap.
- Image tags are `feed-<when the feed was published>-<recipe>`; the recipe is
  a fingerprint of `otp/Dockerfile`, the two configuration files and the
  route short-name rule (`scripts/TripPlannerRecipe.ps1`), so a change to any
  of them gives a new tag and the old image stays to go back to.
- Its custom domain is described under "Custom domains".

### Daily schedule refresh

A scheduled job, `caj-oba-mbta-otprefresh-v2`, keeps the trip planner on the
MBTA's current feed without this computer. It runs every day at 08:30 UTC
(03:30 in Boston in winter, 04:30 in summer), at 4 vCPU and 8 GiB:

1. It compares the feed's publication time and the recipe with the image the
   trip planner is running. The same: it says so and stops, after about 30
   seconds.
2. Otherwise it downloads the feed. A feed that starts later than today is
   left for another day; one that ends within a week is refused.
3. It names the routes that have no short name, and builds the graph with
   the street extract inside its own image.
4. It starts the trip planner on the new graph inside the job, with the Java
   settings production has, and plans two subway trips for 08:30 today and a
   week from today. Each must use transit, and every transit leg must have a
   route name. Until this point nothing outside the job has changed, and a
   failure leaves the trip planner as it was.
5. It adds the graph to `oba-mbta-otp-base` in the registry and changes the
   trip planner's image. Only the image is sent, so the domain, the scale and
   the size stay. Azure moves traffic when the new revision reports healthy.
6. It plans the same trips on the public address. If they fail it puts the
   previous image back.
7. It removes trip planner images from the registry, keeping the newest
   three and the one it replaced.

Every run ends with one line, `OTP_REFRESH_STATUS {...}`, with the result
(`unchanged`, `updated`, `waiting` or `failed`), the reason for a failure,
whether the old image was put back, and how many days the running timetable
has left. The alert `alert-oba-mbta-otp-schedule` reads it hourly and emails
`ag-oba-mbta` once when a run fails (the email says whether the trip planner
is on its old timetable), when the timetable has fewer than 14 days left, or
when no run has reported for 36 hours, and once more when that clears. It is
separate from the server's schedule alert and reads a different marker.

```powershell
.\infra\scripts\Start-TripPlannerRefresh.ps1                    # run it now; does nothing if the feed is unchanged
.\infra\scripts\Start-TripPlannerRefresh.ps1 -Force             # rebuild and publish anyway
.\infra\scripts\Start-TripPlannerRefresh.ps1 -Show <run name>   # what an earlier run did
.\infra\scripts\Deploy-TripPlannerRefresh.ps1                   # after changing the job, the configuration or the short-name rule
```

Measured on 2026-12-24, all started by hand:

| Run | Took | What it did |
| --- | --- | --- |
| `-Measure` | 207 s | Built the graph in 156 s at a peak of 6.1 of 8 GiB, started it in 18 s, four plans found transit. Published nothing. |
| First real run | 336 s | New recipe (short names), same feed: built, checked, pushed a 132 MB layer, switched, checked the public address, removed the oldest image. |
| Unchanged feed, three times | 25 to 37 s | Nothing. |
| `-RehearsePutBack` | about 405 s | Switched to a fresh image, treated the check as failed, put the previous image back; the alert's query reported it, and reported nothing after the next ordinary run. |

- **Not rehearsed:** a failure before the switch (a clash of route names, a
  graph that does not start, a plan without transit), the alert's email
  itself, and a run on the schedule; the first is due at 08:30 UTC on
  2026-12-24.
- **What it may do.** It runs as its own identity, `id-oba-mbta-otp-refresh`,
  with two role assignments: `AcrPush` on the registry, and `Container Apps
  Contributor` on the trip planner app alone. Removing old images uses a
  registry token, `otp-prune`, that can read and delete in the repository
  `oba-mbta-otp` and nowhere else, because a role cannot be limited to one
  repository in this registry. `Deploy-TripPlannerRefresh.ps1` makes the
  token and renews its password on every run; the password is a secret of the
  job and is kept nowhere else.
- **Cost**, at the list prices read on 2026-12-23 ($0.000024 per vCPU-second
  and $0.000003 per GiB-second, so $0.0072 a minute for this job): about 12
  cents a month for the daily runs that find nothing, 4 cents for each new
  feed, 2 cents for the ten minutes the trip planner stays awake after a
  switch, and $0.50 a month for the alert rule. With six feeds a month, about
  $1 a month.
- **After a change to the recipe** (the configuration files, the Dockerfile
  or the short-name rule) run `Deploy-TripPlannerRefresh.ps1`; the next run
  of the job rebuilds the graph although the feed is the same.
- **Streets** are the extract in the job's image, copied from
  `infra/otp/work/graph/boston.osm.pbf` on this computer. For newer streets:
  `Build-TripPlannerImage.ps1 -RefreshMap`, then
  `Deploy-TripPlannerRefresh.ps1`, then `Start-TripPlannerRefresh.ps1 -Force`.
- **Going back** to an earlier image by hand:
  `az containerapp update -g rg-oba-mbta -n ca-oba-mbta-otp-v2 --image crobalvlxddgpszi5y.azurecr.io/oba-mbta-otp:<tag>`.
  If that image holds an older feed or recipe, the job's next run moves the
  trip planner forward again.
- `Deploy-TripPlannerRefresh.ps1` leaves earlier versions of the job's own
  image in the registry (about 0.1 GB each); remove one with
  `az acr repository delete -n crobalvlxddgpszi5y --image oba-mbta-otp-refresh:<tag>`.

### Bike share

Since 2026-12-03 the trip planner reads the Bluebikes station feed
(`otp/router-config.json`): the list of stations with the bikes and free
docks at each, in the GBFS 2.3 format, from
`https://gbfs.bluebikes.com/gbfs/2.3/gbfs.json`. It reads it once at start
and then once a minute while it is awake; nothing is read while it sleeps.
The graph knows nothing about bike share, so the feed can be changed or
removed with a new image and no new graph.

With it the trip planner offers a rented bike between two stations (pick-up
only where a bike is available, drop-off only where a dock is free, as the
feed stands at the moment of planning, also for a trip planned for later)
and answers the station query behind the app's Bikes map layer. Checked on
2026-12-03 with the requests OTPKit 0.17.0 sends:

```powershell
.\infra\scripts\Test-TripPlanner.ps1 -BaseUrl https://mbta-otp.merrimackcomputer.club -Mode BikeRental
.\infra\scripts\Test-TripPlanner.ps1 -BaseUrl https://mbta-otp.merrimackcomputer.club -Mode TransitBikeRental
.\infra\scripts\Test-TripPlanner.ps1 -BaseUrl https://mbta-otp.merrimackcomputer.club -Rentals
```

- **The app shows it only in a region marked for it.** The flag is
  `supportsOtpGraphqlBikeshare` in the region list, false for the public
  "Boston" entry. For a phone, add a region with a link ending in
  `&otp-graphql-bikeshare=true`:
  `onebusaway://add-region?name=MBTA%20bike%20share%20test&oba-url=https%3A%2F%2Fmbta.merrimackcomputer.club&otp-graphql-url=https%3A%2F%2Fmbta-otp.merrimackcomputer.club%2Fotp&otp-graphql-bikeshare=true`
- **In such a region the map wakes the trip planner.** The app's Bikes layer
  is on by default and asks for stations whenever the map is zoomed in to a
  few kilometres or closer, whether or not a trip is being planned. Each
  request keeps the trip planner awake, and billed, for ten minutes.
- **If the feed cannot be reached at start,** the trip planner starts anyway
  and plans transit and walking; bike share stays off until its next start
  (the next wake). A feed address that does not answer at all delays that
  start by five seconds. Tested locally.
- **Network name.** Stations carry the feed's own system id, `lyft_bos`, of
  which the app shows the first word, "Lyft". `"network"` in
  `router-config.json` would replace it; see the trademark term below first.
- **Terms.** The feed is under the
  [Bluebikes Data License Agreement](https://bluebikes.com/data-license-agreement)
  (read 2026-12-03): use in a product or service is allowed, free of charge.
  Not allowed: offering the data as a data set of its own, reaching it other
  than through the published feed, implying endorsement by Bluebikes or the
  municipalities, or using their names and logos as branding without written
  permission. The licence can be withdrawn and the feed changed at any time.

### Start-up and memory

`otp.bicep` starts Java with `-Xmx1400m -Xmn220m -XX:MetaspaceSize=128m`. The
last two were added with bike share. The loaded graph fills about 870 MB of
the heap, and with Java's defaults that left so little spare that reading
the feed at start forced two extra pauses of about two seconds each. The two
settings give that part of the heap more room and stop Java treating newly
loaded code as a reason to pause. Measured on this computer on 2026-12-03 at
1 CPU and 2 GiB, four runs each:

| | Start until healthy | Start until the first plan is answered |
| --- | --- | --- |
| Image before bike share, `-Xmx1400m` only | 20.8 s | 27.1 s |
| Bike share, `-Xmx1400m` only | 26.4 s (two runs) | not measured |
| Bike share, with the two settings | 19.7 s | 23.9 s |

Memory with bike share stayed between 1.36 and 1.58 GiB of the 2 GiB through
60 trip plans in all four modes, four at a time, with none failing. A rented
bike plan took about twice as long as a transit one (1.4 s against 0.7 s in
the middle of that run).

Larger containers, bike share without the two settings: 1.25 vCPU and
2.5 GiB started no faster (26 s); 1.5 vCPU and 3 GiB took 20 s; 2 vCPU and
4 GiB took 15 s. None was tried in Azure.

In Azure the trip planner's own start did not change: 15.7 s on average
before, 16.0 s after (the table at the top of this section). It still goes
to sleep: the minute-by-minute feed reading is outgoing and does not count
as a request. Seen four times on 2026-12-03.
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

**What is in it.** The image (`maglev/Dockerfile`) is the published Maglev
build, unchanged, pinned by commit and digest, plus three things: the MBTA
feed with the short names from `image/route_short_names.py`, the SQLite
database Maglev builds from that feed, and `maglev/config.json`. Maglev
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
  again. Nothing emails when its feed is out of date: the daily feed check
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

- **Daily feed check** (`caj-oba-mbta-feedcheck-v2`, 08:15 UTC). Compares
  the feed in the running image with what the MBTA publishes and prints one
  `OBA_FEED_STATUS` line.
- **"Schedule needs attention"** (`alert-oba-mbta-schedule`) reads that line.
  It emails once when a new feed is published, when the schedule has fewer
  than four days left, or when the check has been silent for 36 hours, and
  once when the problem clears.
- **Restart alert** and **memory alert** on the server. The memory alert
  fires at 90% of the container's 2 GiB by Azure's working-set figure, read
  for each revision by itself. Maglev rests at about 150 to 200 MiB by that
  figure, which does not count the cached database file.
- **Scale-out alert** (`alert-oba-mbta-scaled-out`) emails when more than
  one replica is running. It also fires for a few minutes when Azure
  replaces a replica and the old and new one overlap, as on 2026-12-05.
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
bound) and on 2026-12-05 with the certificate bound; for the trip planner
once, on 2026-12-03, with its certificate bound.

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
