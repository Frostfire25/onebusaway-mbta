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
   a while and several GB of memory. It is finished when the command returns.

   ```powershell
   docker compose run --rm oba_bundler
   $LASTEXITCODE   # 0 means the bundle was built
   ```

4. Start the database and the API server, and watch the server start. It is
   ready when the log shows `Server startup in [...] milliseconds`; press
   `Ctrl+C` to stop watching (the server keeps running).

   ```powershell
   docker compose up -d
   docker compose logs -f oba_app
   ```

5. Try the API:

   ```powershell
   curl.exe "http://localhost:8080/api/where/agencies-with-coverage.json?key=TEST"
   curl.exe "http://localhost:8080/api/where/routes-for-agency/1.json?key=TEST"
   curl.exe "http://localhost:8080/api/where/vehicles-for-agency/1.json?key=TEST"
   ```

   The first should list the MBTA, the second its routes, and the third live
   vehicles from the realtime feed (empty when no service is running).

## Day to day

```powershell
docker compose stop      # stop, keep everything
docker compose up -d     # start again
docker compose down      # remove the containers, keep the bundle and database
docker compose down -v   # remove everything, including the bundle and database
```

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
  Ids in the API are prefixed with the agency, for example route `1_Red`.
- **Network:** only port 8080 is published, and only on `127.0.0.1`. The
  database is not reachable from the host; to inspect it, run
  `docker compose exec oba_database mysql -u oba_user -p oba_database`.
- **API keys:** `TEST` is for local testing. The image also accepts the keys
  used by the official OneBusAway iOS and Android apps.

## Troubleshooting

- **The bundle build is killed or runs out of memory.** The build's Java step
  alone uses up to 3 GB. Docker Desktop on WSL 2 gets half of your PC's memory
  by default; you can raise that with a `memory=` setting in
  `%UserProfile%\.wslconfig`, followed by `wsl --shutdown`.
- **`oba_app` runs out of memory.** Raise `OBA_MAX_HEAP` in `.env`.
- **`Access denied` for `oba_user` after changing a password.** MySQL keeps the
  passwords from when its volume was created. Change them back, or start fresh
  with `docker compose down -v` and rebuild the bundle.

## Not yet verified

This configuration has been checked against the upstream images' scripts and
the live MBTA feeds, but it had not been run when it was written. In particular:

- How long the bundle build takes and how much memory it needs.
- Whether a 3 GB heap suits the API server for a feed this size.
- Which agency prefix stop ids get. The feed lists agency `3` before agency `1`,
  and OneBusAway uses the first agency for stops, so they may be `3_...` rather
  than `1_...`. Realtime is configured with both ids for this reason.
