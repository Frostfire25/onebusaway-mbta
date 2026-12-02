# Maglev local trial

A way to run [Maglev](https://github.com/OneBusAway/maglev), the Go rewrite of the
OneBusAway API server, on this PC with the MBTA feeds, to compare it with the Java
server that production runs. Nothing here deploys anything or touches Azure.

## Run it

Needs Docker Desktop. From the repository root:

```powershell
docker compose -f maglev/docker-compose.yml up -d     # create and start
docker compose -f maglev/docker-compose.yml stop      # stop, keep the data
docker compose -f maglev/docker-compose.yml start     # bring it back (about 5 s)
docker compose -f maglev/docker-compose.yml down -v   # remove it and its data
```

The first start downloads the MBTA schedule and builds a SQLite database from it.
Nothing answers until that is finished: about a minute and a half at the limits in
the compose file. Later starts reuse the database in the `maglev-trial-data` volume.

Then, in a browser:

- <http://127.0.0.1:4100/healthz>
- <http://127.0.0.1:4100/api/where/arrivals-and-departures-for-stop/1_70202.json?key=org.onebusaway.iphone>
  (Government Center)
- <http://127.0.0.1:4100/api/where/stops-for-location.json?lat=42.3594&lon=-71.0593&key=org.onebusaway.iphone>

The port is 4100 on this PC because Watchdog uses 4000, Maglev's default.

## Files

- `config.mbta.json`: Maglev's configuration for the MBTA. One static feed, which
  carries both agencies (`1` MBTA, `3` Cape Cod RTA), and the three realtime feeds,
  polled every 30 seconds. It accepts the same two API keys production does (the
  iPhone and Android apps' keys).
- `docker-compose.yml`: the pinned image, the port, the data volume, and limits of
  0.5 vCPU and 1 GiB with no swap.

## Things that are easy to get wrong

- Pin the image by its `sha-` tag. `latest` on Docker Hub is the 0.1.1 build from
  February 2026; current builds are published only under commit tags.
- With `"env": "production"` Maglev will not start without a protected API key. The
  compose file supplies a placeholder through `GTFS_PROTECTED_API_KEYS`, so no secret
  is committed.
- Keep `agency-ids` on the realtime feed. Started from command-line flags instead of
  this file, which cannot set them, Maglev left 39 of 117 alerts out of
  `alerts-for-agency/1.pb`.

## What was measured (30 November 2026, image `sha-b6cfcb9f…`)

| Limits | Cold start to first answer | At 2 requests/s, arrivals call | Saturates at |
| --- | --- | --- | --- |
| 0.25 vCPU, 0.5 GiB | 246 s | median 0.5 s, 95th percentile 3.2 s | about 4 requests/s |
| 0.5 vCPU, 1 GiB | 97 s | median 0.11 s, 95th percentile 0.6 s | about 9 requests/s |
| 1 vCPU, 2 GiB | 40 s | median 0.08 s, 95th percentile 0.2 s | about 23 requests/s |

At rest the process holds about 70 MB and uses under 1% of a core. During the import
it peaks near 190 MB and writes up to 902 MB to its data directory, which settles to
a 462 MB database.
