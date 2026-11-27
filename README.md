# onebusaway-mbta

Runs a [OneBusAway](https://onebusaway.org/) API server for the MBTA with Docker,
using the published images from
[onebusaway-docker](https://github.com/OneBusAway/onebusaway-docker).

| Service | Image | Purpose |
| --- | --- | --- |
| `oba_bundler` | `opentransitsoftwarefoundation/onebusaway-bundle-builder` | Run on demand. Downloads the MBTA GTFS feed and builds the transit data bundle. |
| `oba_app` | `opentransitsoftwarefoundation/onebusaway-api-webapp` | The API server, on port 8080, with MBTA realtime feeds. |
| `oba_database` | `mysql:8.4` | Stores API keys and other server state. |

The bundle and the database live in Docker volumes (`onebusaway-mbta_oba-bundle`
and `onebusaway-mbta_mysql-data`), so they survive restarts and `docker compose down`.

## Run it locally (Windows PowerShell)

You need [Docker Desktop](https://www.docker.com/products/docker-desktop/) running
with its default WSL 2 backend. Run the commands from this folder.

1. Check that Docker works:

   ```powershell
   docker version
   docker compose version
   ```

2. Create your settings file, then replace both `change-me` passwords in it:

   ```powershell
   Copy-Item .env.example .env
   notepad .env
   ```

3. Build the MBTA bundle. This downloads the feed and processes it, which takes
   about 3 minutes and about 3 GB of memory. It is finished when the command
   returns. The log contains some `ERROR` lines about individual trips and
   stops in the feed; they do not stop the build.

   ```powershell
   docker compose run --rm oba_bundler
   $LASTEXITCODE   # 0 means the bundle was built
   ```

4. Start the database and the API server, and watch the server start. It is
   ready when the log shows `Server startup in [...] milliseconds`, about a
   minute after starting; press `Ctrl+C` to stop watching (the server keeps
   running).

   ```powershell
   docker compose up -d
   docker compose logs -f oba_app
   ```

5. Try the API:

   ```powershell
   curl.exe "http://localhost:8080/api/where/agencies-with-coverage.json?key=TEST"
   curl.exe "http://localhost:8080/api/where/routes-for-agency/1.json?key=TEST"
   curl.exe "http://localhost:8080/api/where/vehicles-for-agency/1.json?key=TEST"
   curl.exe "http://localhost:8080/api/where/arrivals-and-departures-for-stop/1_70202.json?key=TEST"
   ```

   The first should list the MBTA, the second its routes, the third live
   vehicles from the realtime feed, and the fourth the next Green Line trains
   at Government Center, where `"predicted":true` marks a realtime prediction.
   The last two are empty when no service is running, and realtime takes up
   to a minute to appear after the server starts.

## Day to day

```powershell
docker compose stop      # stop, keep everything
docker compose up -d     # start again
docker compose down      # remove the containers, keep the bundle and database
docker compose down -v   # remove everything, including the bundle and database
```

After restarting the PC or Docker Desktop, run `docker compose up -d` again:
the database restarts by itself, but the API server does not.

### Updating the bundle

The MBTA publishes a new feed several times a month, and each feed only covers
a few weeks of service, so the bundle needs rebuilding regularly. Stop the
server first, because the build rewrites the files it is reading:

```powershell
docker compose stop oba_app
docker compose run --rm oba_bundler
docker compose up -d
```

## Configuration

Settings you are likely to change are in `.env` (see `.env.example`). The rest
is in `docker-compose.yml`:

- **Feeds:** static GTFS from `https://cdn.mbta.com/MBTA_GTFS.zip`; realtime trip
  updates, vehicle positions and alerts from `https://cdn.mbta.com/realtime/`,
  polled every 30 seconds. None of them need an API key.
- **Agencies:** the feed contains agency `1` (MBTA) and `3` (Cape Cod RTA).
  Ids in the API are prefixed with the agency: MBTA routes and all stops use
  `1_` (route `1_Red`, stop `1_70202`), and the one Cape Cod route is
  `3_CapeFlyer`.
- **Network:** only port 8080 is published, and only on `127.0.0.1`. The
  database is not reachable from the host; to inspect it, run
  `docker compose exec oba_database mysql -u oba_user -p oba_database`.
- **API keys:** `TEST` is for local testing. The image also accepts the keys
  used by the official OneBusAway iOS and Android apps.

## Troubleshooting

- **The bundle build is killed or runs out of memory.** The build peaks at a
  little over 3 GB. Docker Desktop on WSL 2 gets half of your PC's memory by
  default; you can raise that with a `memory=` setting in
  `%UserProfile%\.wslconfig`, followed by `wsl --shutdown`.
- **`oba_app` runs out of memory.** Raise `OBA_MAX_HEAP` in `.env`.
- **`Access denied` for `oba_user` after changing a password.** MySQL keeps the
  passwords from when its volume was created. Change them back, or start fresh
  with `docker compose down -v` and rebuild the bundle.

## What has been verified

Run on 2026-11-26 on Windows 11 with Docker Desktop (engine 29.9.3, WSL 2,
16 CPUs, 7.6 GB of memory for Docker), using the feed version
`Fall 2026, 2026-11-25, version D`:

- **Bundle build:** about 2.5 to 3 minutes, peaking at a little over 3 GB of
  memory. The bundle is 340 MB.
- **API server:** starts in about a minute. With a 3 GB heap limit it held
  about 450 MB of live data and the container used 1.6 to 1.9 GB.
- **Data:** 367 MBTA routes, 10,229 stops and the CapeFLYER route are served.
- **Realtime:** about 250 live vehicles, predictions on arrivals for bus and
  subway stops, and service alerts were all present late on a holiday evening.
- **Persistence:** the bundle and the database were unchanged after
  `docker compose down` followed by `docker compose up -d`.
- **Updating the bundle:** the three commands above rebuilt the bundle and
  brought the server back with realtime.

Not yet verified:

- Reaching the API from another device with `OBA_BIND_ADDRESS=0.0.0.0`.
- Memory use over days of running, or at weekday peak service.
- The official OneBusAway phone apps pointed at this server.
