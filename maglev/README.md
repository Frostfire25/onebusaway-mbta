# Maglev local trial

Two ways to run [Maglev](https://github.com/OneBusAway/maglev), the Go rewrite of the
OneBusAway API server, on this PC with the MBTA feeds. It was made to compare Maglev
with the Java server that production ran until 2026-12-05; production now runs the
baked image. Nothing here deploys anything or touches Azure.

The limits used in this folder, mostly 0.5 vCPU and 1 GiB, are for testing on this
PC. They are not the server's size: in Azure the server has 1 vCPU and 2 GiB, with
up to 2 replicas, set in `infra/main.bicep`.

| | Stock image | Baked image |
| --- | --- | --- |
| What it is | Maglev as published, with `config.mbta.json` mounted | Maglev plus the MBTA feed, the database built from it, and `infra/maglev/config.json` |
| Schedule | Downloads the MBTA's feed at every start and once a day | The feed in the image; a new feed means a new image |
| Route short names ("Red", "Fitchburg") | No: the MBTA's feed has none for 27 routes | Yes, when the feed is run through `route_short_names.py` first |
| First answer on an empty disk, 0.5 vCPU / 1 GiB | 97 to 105 s | 8 s |
| Port on this PC | 4100 | 4109 |

Both pin Maglev by commit, because `latest` on Docker Hub is the 0.1.1 build from
February 2026 and current builds are published only under `sha-` tags.

## Stock image

Needs Docker Desktop. From the repository root:

```powershell
docker compose -f maglev/docker-compose.yml up -d     # create and start
docker compose -f maglev/docker-compose.yml stop      # stop, keep the data
docker compose -f maglev/docker-compose.yml start     # bring it back
docker compose -f maglev/docker-compose.yml down -v   # remove it and its data
```

The first start downloads the schedule and builds a SQLite database from it. Nothing
answers until that is finished. Later starts reuse the database in the
`maglev-trial-data` volume and take 5 to 30 s.

- <http://127.0.0.1:4100/healthz>
- <http://127.0.0.1:4100/api/where/arrivals-and-departures-for-stop/1_70202.json?key=org.onebusaway.iphone>
  (Government Center)

## Baked image

The recipe is `infra/maglev/Dockerfile`, the image the server in Azure runs (see
`infra/README.md`). The build script downloads the MBTA's feed,
gives it the short names from `infra/image/route_short_names.py`, and builds:

```powershell
$build = .\infra\scripts\Build-MaglevImage.ps1
docker run -d --name maglev-trial-baked --cpus 0.5 --memory 1g --memory-swap 1g `
  -p 127.0.0.1:4109:8080 -e TZ=America/New_York `
  -e GTFS_PROTECTED_API_KEYS=maglev-local-trial $build.Image
```

The build runs Maglev once to import the feed and copies the finished database into
the image, which comes to about 770 MB (195 MB to download). It took 51 to 65 s on
this PC on mains power and 143 s on low battery. Maglev recognises the database at
start by the feed's hash and path and skips the import.

- <http://127.0.0.1:4109/healthz>
- <http://127.0.0.1:4109/api/where/arrivals-and-departures-for-stop/1_70068.json?key=org.onebusaway.iphone>
  (Harvard, Red Line)

`docker rm -f maglev-trial-baked` removes it.

## Files

- `config.mbta.json`: configuration for the stock image. One static feed, which
  carries both agencies (`1` MBTA, `3` Cape Cod RTA), and the three realtime feeds,
  polled every 30 seconds. It accepts the two phone-app API keys.
- `docker-compose.yml`: the stock image, pinned, with a data volume and local test
  limits of 0.5 vCPU and 1 GiB with no swap.
- `infra/maglev/Dockerfile`, `infra/maglev/config.json` (outside this folder): the
  baked image. The configuration is the same except that the feed is the file in the
  image, the port is 8080 (the port production's ingress and probes use) and log
  lines are JSON.

## Things that are easy to get wrong

- With `"env": "production"` Maglev will not start without a protected API key. It
  comes from the `GTFS_PROTECTED_API_KEYS` variable here, so no secret is committed.
- Keep `agency-ids` on the realtime feed. Started from command-line flags instead of
  a configuration file, which cannot set them, Maglev left 39 of 117 alerts out of
  `alerts-for-agency/1.pb`.
- Maglev drops any answer that takes more than 10 seconds to produce.
  `vehicles-for-agency/1.json` takes about 5 s at 1 vCPU and 12 to 14 s at 0.5 vCPU,
  so at 0.5 vCPU it returns nothing.
- Maglev's daily schedule check gives up after 5 minutes. On the stock image at
  0.5 vCPU a changed MBTA feed took 154 s to load with this PC on mains power, and
  ran out of time with it on low battery (roughly a third of the speed).
- Timings on this PC depend on its power state. On low battery the same import took
  270 to 425 s where it takes about 100 s on mains.

## What was measured

Image `sha-b6cfcb9f…` on 30 November 2026 and `sha-e3336f38…` on 1 December 2026,
PC on mains power. "Stock" starts are from an empty disk.

| Limits | Stock: first answer | Baked: first answer | Arrivals call at 2 requests/s | Saturates at |
| --- | --- | --- | --- | --- |
| 0.25 vCPU, 0.5 GiB | 246 s | 8 s | median 0.4 to 0.5 s, 95th percentile 2 to 3 s | about 4 requests/s |
| 0.5 vCPU, 1 GiB | 97 to 105 s | 8 s | median 0.1 s, 95th percentile 0.5 to 0.6 s | about 9 requests/s |
| 1 vCPU, 2 GiB | 40 s | not measured | median 0.08 s, 95th percentile 0.2 s | about 23 requests/s |

At rest the process holds 45 to 75 MB and uses under 1% of a core. An import peaks
near 280 MB of process memory and leaves up to 950 MB in the data folder (a 484 MB
database and a write-ahead log of the same size). The baked image never imports, so
its data folder stays at the size of the database.
