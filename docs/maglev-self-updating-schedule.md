# The server keeps its own schedule up to date

**Status: in production since 24 December 2026, 00:35 US Eastern**, as
revision `ca-oba-mbta-api-v2--d20261224052753`. The first automatic update
has not happened yet: the server holds the MBTA's feed of 22 December, which
was current when it was deployed.

The server (Maglev) fetches the MBTA's timetable by itself. No job, no script
and no PC is involved, and nothing is added to the bill. This page says how it
works, what was measured, what tells you when it fails, and what it does not
guard against. Day-to-day commands are in [infra/README.md](../infra/README.md).

## How it works

- **Every 24 hours, counted from when the container started**, Maglev
  downloads `https://cdn.mbta.com/MBTA_GTFS.zip`. Not at midnight: at
  whatever time of day that replica last started.
- If the feed is the one it holds, it does nothing more.
- If it differs, it loads it while it goes on answering, then switches.
- If the download or the load fails, it keeps the timetable it has, writes
  `Error updating GTFS data` to its log, and tries again 24 hours later.
- At every start it also downloads the feed and compares. The image carries
  the database of the feed that was current when the image was built, so a
  start loads nothing until the MBTA publishes again. After that, a start
  loads the new feed before it answers anything.
- Route short names ("Red", "Fitchburg") are added by Maglev each time it
  loads a feed, from the `route-short-name-fallback` setting in
  `infra/maglev/config.json`.

The MBTA publishes about ten feeds a month.

## The Maglev build

The image is built from `Frostfire25/maglev` at commit `b16df093`. That is
upstream Maglev's `main` of 23 December 2026 (`032affca`) plus two commits
that upstream does not have:

- the route short-name setting;
- a cancelled trip carries its scheduled stops in its status. Without them
  the iPhone app (26.4.0) closed when it opened such a stop.

Production ran upstream's build of 2 December (`0772fd4c`) until then, so
the image also brought three weeks of upstream changes with it. To move to
another commit, change `MaglevCommit` in `infra/scripts/Build-MaglevImage.ps1`
and run `Deploy.ps1`.

## What was measured

On this PC in Docker at the server's size, 1 vCPU and 2 GiB, on the night of
23 December 2026, with the image that was deployed. Requests were sent every
two seconds throughout: arrivals, nearby stops, trip details, a route and the
agency list.

**The PC was slow that night.** Three sessions were using Docker, and the
same build measured elsewhere on the PC the same evening took about a
quarter of the time for the same work. The times below marked "slow PC" are
upper bounds, not what to expect.

| What | Result |
| --- | --- |
| Start, feed unchanged since the image was built | 9 s. Nothing was loaded. |
| Start from an empty disk on the feed of 22 December | 230 s (slow PC). Another session measured 43 s for the same build that evening. |
| Reload from the feed of 22 December to the large one of 3 December (215,000 trips, a 1 GB database) | 293 s (slow PC), inside Maglev's five-minute limit with seven seconds to spare. None of 147 requests failed; median 0.24 s, slowest 5.3 s. Azure's health check never failed. |
| Reload onto the feed of 22 December | Not finished here. Another session measured 66 s for the same build. |
| Memory during a reload | The Maglev process rose from about 60 MB to 530 MB. It was never stopped for memory. |
| Disk during a reload onto the large feed | 2.07 GB in the data folder. The server's container has 4 GiB. |
| Feed address unreachable at reload time | Error logged, timetable kept. |
| In Azure: start, feed unchanged since the image was built | Listening 18 s after the revision was created. Nothing was loaded. |
| In the registry: the image build's load of the feed of 22 December | 105 s |

**Carried over from 5 December 2026**, measured then at 1 vCPU on the
earlier build and not repeated, because Docker Desktop was closed on the PC
before these runs came round. The session that reviewed upstream's changes
reports the reload code unchanged in these respects.

| What | Result on 5 December |
| --- | --- |
| Start when the MBTA has published since the image was built (the large feed) | 146 s, with the port closed throughout |
| Start with the feed address unreachable | Gives up after about 150 s and stops, without ever answering |
| The address returns a web page, a cut-off zip, or a feed without `stop_times.txt`, at reload time | Error logged, timetable kept |
| The address returns a valid feed holding only 200 trips | **Accepted.** Arrivals stopped and Maglev reported itself healthy |
| Reload onto the large feed | 133 and 138 s, on a quiet PC |

Upstream report #2313 (the service area lost when a reload passes five
minutes) is fixed in the build now deployed: it keeps the previous value.

## Two replicas

The server runs one replica and may run a second while memory is above 95%,
which has not been seen. Each replica has its own copy of the timetable and
its own 24-hour clock. So for up to a day after the MBTA publishes, one can
hold the new feed and the other the old. A rider's requests are shared
between them, so a trip or stop that exists only in the newer feed can be
listed by one replica and unknown to the other: the app would show an error
for that one trip, and the next request might succeed. On the days the feeds
of 27 November and 1 December differed, 16% of the newer feed's trips were
unknown to the older.

## A start after the MBTA has published

A replica that Azure starts after the MBTA has published since the image was
built loads the new feed before it opens its port: 146 seconds on this PC
with the largest feed seen. With one replica, nothing answers meanwhile.

The start-up probe in `infra/modules/app.bicep` gives a start ten minutes
and holds the liveness probe back until the port is open. Without it the
liveness probe would have stopped a container that was still loading after
about five minutes, and started it again, without end. The probe is on the running revision as written (first check after 10 s, then every 10 s, 60 times). A start that has to load a feed has not happened in Azure yet.

Running `Deploy.ps1` puts the current feed into a new image and brings a
start back to seconds, until the MBTA next publishes.

A start also needs the MBTA's download server. If Azure restarts the replica
while that server is down, Maglev gives up after about two and a half
minutes and Azure starts it again, until the download works.

## How you learn of a failure

The feed check (`infra/scripts/feed-check.sh`) runs every six hours. It asks
the running server which feed it holds, downloads the MBTA's, and prints one
line. The alert "OneBusAway schedule needs attention" reads the newest line
and emails once when a problem appears and once when it clears:

- **the server has gone more than 36 hours without taking the MBTA's current
  feed.** A server whose daily update works never passes about 24. This is
  the email a failed reload ends in. If the MBTA publishes again inside the
  36 hours, the count starts again;
- its timetable ends in fewer than 14 days. The MBTA has published a new
  season's feed as little as nine days before the old one ended, so this can
  email around a change of season with nothing wrong, and says so;
- the check got no answer from the server, or could not download the feed;
- the check has printed nothing for 18 hours.

The check ran in Azure at 00:36 on 24 December and reported the server
current. The alert's query was run against a made-up line for each case
above and against the real log. The alert itself has not yet been seen to
email for a server that is behind.

## If a reload runs out of time

Maglev gives a daily reload five minutes. How long one takes in Azure is not
known yet. A start took 18 seconds in Azure and 9 on this PC, so expect
roughly twice this PC's quiet times: about two minutes for a feed like today's,
and four to five for a two-season feed like 3 December's, which is close to
the limit. Feeds of that size come at each change of season.

- **Cut off before the new timetable is stored:** the old one stays in use
  and `Error updating GTFS data` is logged. The next day's reload would be
  cut off the same way, so the server falls behind and the alert emails
  after 36 hours. The cure is `Deploy.ps1`: the image build loads the feed
  with no time limit, and so does a start.
- **Cut off after it is stored:** the new timetable is in use. Maglev logs
  `Failed to precompute stop directions` and works them out on request. No
  email, and nothing a rider would notice was seen in tests.

To see how long reloads took, in the Azure portal open `log-oba-mbta`, Logs,
and run:

```kusto
ContainerAppConsoleLogs_CL
| where ContainerAppName_s == 'ca-oba-mbta-api-v2'
| extend j = parse_json(Log_s)
| where j.msg in ('GTFS validation filtered invalid trips', 'GTFS feed valid',
    'Error updating GTFS data', 'Failed to precompute stop directions')
| project TimeGenerated, msg = tostring(j.msg), error = tostring(j.error)
| order by TimeGenerated asc
```

A reload that found a new feed shows `GTFS validation filtered invalid
trips` a few seconds after it began and `GTFS feed valid` when it finished;
the time between them is the reload. A day with no new feed shows `GTFS
feed valid` alone.

## How you know an update happened

No email is sent for a successful update. To see which feed the server holds
and when it loaded it:

```powershell
(Invoke-RestMethod https://mbta.merrimackcomputer.club/healthz?verbose=true).dataFreshness
```

`staticGtfsLastUpdated` moves to the time of the reload, and
`staticGtfsHash` becomes the SHA-256 of the MBTA's file. The feed check
prints the same in the log every six hours.

## Not covered

1. **A feed that loads but is wrong.** Maglev takes any feed it can read.
   Nothing here compares a new feed with the old one before it is used.
2. **Upstream report #2228:** a trip-details request that is being answered
   at the instant a reload switches timetables can mix the two. Not seen in
   any test. The next request is answered correctly.
3. **Alerts at a stop with no arrivals.** Since this build, an alert the MBTA
   ties to a route and a stop together is shown on that route's arrivals,
   not on the stop. A stop with no arrivals coming shows no such alert. The
   Green Line is closed downtown on 9 to 10 and 16 to 24 January 2027; the
   closed platforms would show neither trains nor the alert. Not fixed.
4. **The trip planner** has its own copy of the timetable and is not updated
   by any of this.
