# Maglev keeping its own schedule up to date

**Status on 5 December 2026: built and measured on this PC. Not deployed.
Nothing in Azure was changed.**

The server (Maglev) can fetch a new MBTA timetable by itself, with no separate
job and no PC involved. This page says what was changed to allow that, what
was measured, what it costs, how to switch it on, and what is still missing.

## The short answer

- **It works at the size production runs at now, 1 vCPU and 2 GiB.** A reload
  to the MBTA's current feed took 133 and 138 seconds. No request failed; a
  few took two to three seconds.
- **It does not work at 0.5 vCPU and 1 GiB with the current feed.** The reload
  ran past Maglev's five-minute limit both times it was tried, and it needs
  more disk than Azure gives a container of that size.
- **It costs nothing extra.** There is no job and no storage to pay for.
- **Three things are missing before it can be relied on.** Nothing tells you
  when a reload fails, Maglev accepts any feed it can read, and the image
  runs a Maglev build that has not been reviewed. See "What is still missing".

## What was changed in this repository

| File | Change |
| --- | --- |
| `infra/maglev/config.json` | The feed is now the MBTA's address, not a file in the image. Route short names come from a new Maglev setting, `route-short-name-fallback`. |
| `infra/maglev/Dockerfile` | The build lets Maglev download and import the feed, and keeps the database. The feed file itself is no longer in the image. |
| `infra/scripts/Build-MaglevImage.ps1` | Builds Maglev from source first, because the setting is not in a published Maglev image. `-FeedUrl` and `-FeedLastModified` are gone: the image always holds the feed that is current when it is built. |
| `infra/modules/maglev-revision.json` | A start-up check that gives a start about ten minutes before Azure gives up on it. |

`infra/README.md` and `maglev/README.md` still describe the old image. They
are being rewritten on the base branch and will be brought into line after
that.

**The Maglev build.** The image is built from `Frostfire25/maglev` at commit
`7ef1f036`, which is upstream Maglev as of 4 December (`1a982898`) plus the
short-name setting. Production runs upstream `0772fd4c`, so this image also
brings every upstream change made in between.

**Route short names.** Checked against production on 5 December: all 402
routes have the same short name ("Red", "Fitchburg", "Charlestown Ferry").
`infra/image/route_short_names.py` is no longer used for Maglev.

## How Maglev updates

Read from Maglev's source, and seen in the test runs:

- Every 24 hours, **counted from when the container started**, it downloads
  the feed. Not at midnight: at whatever time of day it last started.
- If the feed is the same as the one it holds, it does nothing more.
- If it differs, it imports it while still answering requests, then switches.
- If the download or the import fails, it keeps the old timetable, writes an
  error to its log, and tries again 24 hours later.
- At every start it also downloads the feed and compares. The database in the
  image saves it from importing only while the MBTA has not published since
  the image was built. The MBTA publishes about ten times a month.

## What was measured

All on this PC in Docker, between 23:30 on 4 December and 00:50 on
5 December, on mains power, with the real MBTA feeds of 27 November,
1 December and 3 December. Requests were sent every two seconds throughout:
arrivals, nearby stops, trip details, a route and the agency list. Production
received 87 requests in the 24 hours to 23:00 on 4 December.

To avoid waiting 24 hours, the reload runs used a copy of Maglev with one
change: the 24 hours shortened to a few minutes. The unchanged build was used
for the image and for the start-up runs.

### A reload to a changed feed

The 3 December feed is twice the size of the one before it (215,000 trips
against 98,000), because it holds two schedule periods. Its database is
1.06 GB.

| Size | From feed, to feed | Took | Requests meanwhile: median, 95th percentile, slowest | Outcome |
| --- | --- | --- | --- | --- |
| 0.5 vCPU, 1 GiB | 27 Nov to 1 Dec | 150 s | 0.09 s, 1.1 s, 6.2 s | Good |
| 0.5 vCPU, 1 GiB | 1 Dec to 3 Dec | over 300 s, twice | 0.03 to 0.04 s, 0.3 to 0.4 s, 5.1 s | **New timetable loaded, but the limit was passed; see below** |
| 0.75 vCPU, 1.5 GiB | 1 Dec to 3 Dec | 236 s | 0.06 s, 1.2 s, 2.7 s | Good, with little to spare |
| 1 vCPU, 2 GiB | 1 Dec to 3 Dec | 138 s, and 133 s a second time | 0.04 s, 2.1 s, 2.9 s | Good |

- **No request failed in any run** (574 requests during the reloads), and the
  health check Azure uses never failed.
- **Memory.** The Maglev process rose from about 60 MB to at most 514 MB. It
  was never stopped for memory, at any size.
- **Disk.** During and after a reload to the 3 December feed the data folder
  held 2.07 GB. Azure's documentation gives a container of 0.5 vCPU or less
  2 GiB of disk, and one of up to 1 vCPU 4 GiB. I expect Azure to stop a
  container that goes over; that was not tried.
- **Past the five-minute limit**, Maglev had already stored the new timetable
  but gave up on the steps after it. It then reported the MBTA's service area
  as having no size, and works out each stop's direction on request instead
  of in advance. From the source, that lasts until the next reload, 24 hours
  later; in the test the shortened interval repaired it after two minutes.
  This is upstream report #2313, reproduced here with the real feed.

The first two rows were run on the build production uses (`0772fd4c`) while
another session was load-testing in Docker on this PC. The 0.5 vCPU run was
repeated on the new build with nothing else running, with the same result.
Timings in Azure were not measured and may differ.

### A start

| Case | 0.5 vCPU, 1 GiB | 1 vCPU, 2 GiB |
| --- | --- | --- |
| Feed unchanged since the image was built (the real image, the MBTA's real address) | 21 s | 12 and 16 s |
| Feed changed since the image was built (database of 1 Dec, feed of 3 Dec) | **329 s** | 146 s |
| Feed address not reachable | Gives up after 153 s and stops, without ever answering | not run |

- Maglev does not answer anything, not even the health check, until a start
  is finished.
- **At 0.5 vCPU the 329 seconds are longer than Azure's checks allow.** The
  Maglev revision has a check that stops a container whose port stays closed
  for about 300 seconds. It would be stopped, started and stopped again
  without end, as the trip planner was on 4 December. At 1 vCPU the 146
  seconds fit.
- The start-up check added to `maglev-revision.json` allows about ten
  minutes. It has not been run in Azure.
- **A start now needs the MBTA's download server.** With the feed in the
  image it did not. If Azure restarts the container while that server is
  down, Maglev stays down until it is back.

### A feed that is unreachable or broken, at reload time

Run at 1 vCPU. In the first four cases Maglev logged
`Error updating GTFS data`, kept the timetable it had, and went on answering.

| What the address returned | Result |
| --- | --- |
| Nothing (server unreachable) | Old timetable kept |
| A web page in place of the zip file | Old timetable kept |
| A zip file cut off after a third | Old timetable kept |
| A feed with `stop_times.txt` missing | Old timetable kept |
| **A valid feed holding only 200 trips** | **Accepted.** Arrivals at Harvard went from 4 to none, and Maglev reported itself healthy |

## The two open upstream reports

- **#2313, service area lost when a reload runs out of time.** Real, and
  described above. At 1 vCPU the reload used under half of the five minutes
  on this PC. It would matter again if the feed grew much larger or Azure's
  processor is much slower than this PC's.
- **#2228, trip details can mix the old and new timetable.** Only a request
  that is being answered at the instant the new timetable is switched in can
  be affected. I did not see it, and with one reload on the days the MBTA
  publishes and under a hundred requests a day I do not expect to. The next
  request is answered correctly.

## Cost

Nothing is added. The update runs inside the container that is already paid
for.

| Size | A 730-hour month |
| --- | --- |
| 0.5 vCPU, 1 GiB | $39.42 |
| 0.75 vCPU, 1.5 GiB | $59.13 |
| 1 vCPU, 2 GiB (production now) | $78.84 |

Prices are Azure's published rates for Container Apps in Central US, read
from `prices.azure.com` on 4 December: $0.000024 per vCPU-second and
$0.000003 per GiB-second, before the monthly free grant of about $5.40.

## How to switch it on

Nothing new is needed in Azure: no identity, credential or role. You need
what you already use: `az login` as yourself, and Docker Desktop running.

The image was built and started on this PC as
`oba-mbta-maglev:feed-20261203T210112Z-7ef1f03-76773446`. It has not been
pushed. If the MBTA has published since, build again.

```powershell
.\infra\scripts\Set-MaglevSplit.ps1 -Status            # what is running now
$m = .\infra\scripts\Build-MaglevImage.ps1             # about three minutes
az acr login --name crobalvlxddgpszi5y
docker tag $m.Image crobalvlxddgpszi5y.azurecr.io/$($m.Image)
docker push crobalvlxddgpszi5y.azurecr.io/$($m.Image)
.\infra\scripts\Set-MaglevSplit.ps1 -Image $m.Image -Cpu 1 -MaglevPercent 100
```

- **Give `-Cpu 1`.** The script's default is 0.5, which is too small for this
  image.
- The last command starts a new revision with no traffic, waits for it to be
  healthy, checks that it answers on the `maglev` address, and only then
  moves all traffic to it and stops the previous one.
- The script is the one on this branch's base on 5 December (`d2165c1`). That
  branch is being rewritten, so its name or options may change.
- The reload will run each day at the time of day this revision started. To
  have it near midnight Eastern, run the last command near midnight.

**Look before and after**, on the address `-Status` prints as `MaglevOnlyUrl`:

```powershell
$u = '<MaglevOnlyUrl>'; $k = 'key=org.onebusaway.iphone'
(Invoke-RestMethod "$u/healthz?verbose=true").dataFreshness                                        # which feed it holds, and since when
(Invoke-RestMethod "$u/api/where/agencies-with-coverage.json?$k").data.list | Select-Object agencyId, latSpan   # 1 and 3, neither 0
@((Invoke-RestMethod "$u/api/where/routes-for-agency/1.json?$k").data.list | Where-Object { -not $_.shortName }).Count   # 0
```

`staticGtfsHash` is the SHA-256 of the feed Maglev holds. Compare it with
`(Get-FileHash <a download of https://cdn.mbta.com/MBTA_GTFS.zip> -Algorithm SHA256).Hash`.

**To go back** to the image that ran on 5 December, with the feed built in:

```powershell
.\infra\scripts\Set-MaglevSplit.ps1 -Image oba-mbta-maglev:feed-20261203T210112Z-0772fd4-e7f1385f -Cpu 1 -MaglevPercent 100
```

## How you would learn of a failed reload

**Today you would not.** Maglev writes the failure to its log and nothing
reads it. These are the lines, all at level `ERROR`:

| Log line | Meaning |
| --- | --- |
| `Error updating GTFS data` | The daily reload failed. The old timetable is still in use. |
| `Failed to precompute stop directions` | A reload passed the five-minute limit. The new timetable is in use, the service area is not. |
| `failed to build application` | A start failed, for example because the feed could not be downloaded. |

An email for them means adding those lines to the query of the existing alert
"schedule or database needs attention". That is a change in Azure and was not
made. I could not try the query either: reading the log workspace asked for a
new sign-in.

A log line does not cover a feed that loads but is wrong, or a Maglev that is
simply behind. For those, something has to compare `staticGtfsHash` with the
MBTA's file from outside, as the daily feed check did for the Java server.

## What is still missing

1. **An alert**, as above.
2. **No check of what a feed contains.** Maglev takes any feed it can read.
   The MBTA publishing a damaged but readable feed is the case nothing here
   guards against.
3. **The Maglev build is not reviewed and not upstream.** It also moves
   production from upstream `0772fd4c` to `1a982898`. I checked route names,
   arrivals, stops, trip details and the agency list on it, and nothing else.
4. **A restart after the MBTA has published takes about two and a half
   minutes** at 1 vCPU, and nothing answers meanwhile, because there is one
   replica. Building and deploying the image again brings that back to about
   15 seconds until the next publication. How often Azure restarts the
   replica is not known.
5. **The unchanged build has not been watched through a real 24 hours.** The
   reload was only seen on the copy with the shortened interval.
6. **Nothing was run in Azure**: not the image, the start-up check, the
   disk limit or the timings.
7. **The trip planner** has its own copy of the timetable and is not updated
   by any of this.
