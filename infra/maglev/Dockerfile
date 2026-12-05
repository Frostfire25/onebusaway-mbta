# syntax=docker/dockerfile:1
# check=skip=InvalidDefaultArgInFrom
#
# Maglev (the Go rewrite of the OneBusAway API server) for the MBTA, with the
# schedule that was current at build time already imported.
#
# Maglev reads the MBTA's schedule from its address (config.json) and checks
# that address again every 24 hours, counted from when it started. A changed
# feed is imported while it keeps answering. Left to itself it would also
# import the whole feed at every start, which takes minutes on a small
# container. So the build runs Maglev once, lets it download and import the
# feed, and keeps the database. Maglev recognises a database by the feed's
# content, the address it came from and its path, so a start on that same feed
# only downloads the feed and compares. Once the MBTA has published a newer
# feed than the one in the image, a start imports it; see
# docs/maglev-self-updating-schedule.md for how long that takes.
#
# Route short names ("Red", "Fitchburg") come from the route-short-name-fallback
# setting in config.json, which needs a Maglev build that has it. The feed is
# stored as the MBTA publishes it; infra/image/route_short_names.py is not used.
#
# Build with infra/scripts/Build-MaglevImage.ps1, which builds that Maglev from
# source, downloads the feed to learn which one it is, and passes both in. By
# hand:
#
#   docker build --build-arg MAGLEV_IMAGE=<a Maglev image> -t oba-mbta-maglev:local infra/maglev

# A Maglev image whose configuration accepts route-short-name-fallback. There
# is no default on purpose: the build stops if none is given.
ARG MAGLEV_IMAGE

# Stage 1: run Maglev once so that it downloads and imports the feed, and stop
# it cleanly. A clean stop folds the write-ahead log into gtfs.db, which is
# then complete by itself. The configuration and the database path must be the
# same here and in the final image, or Maglev will not recognise the database.
FROM ${MAGLEV_IMAGE} AS import
COPY --chown=maglev:maglev config.json /app/config.json
# The SHA-256 of the feed the build script downloaded, which the image tag and
# labels describe. Also makes this step run again when the feed has changed.
ARG FEED_SHA256=
RUN GTFS_PROTECTED_API_KEYS=build-only ./maglev -f config.json > /tmp/import.log 2>&1 & pid=$!; \
    tries=0; \
    until wget -q -O - http://localhost:8080/healthz 2>/dev/null | grep -q '"ok"'; do \
      kill -0 "$pid" 2>/dev/null || { tail -n 30 /tmp/import.log; exit 1; }; \
      tries=$((tries + 1)); [ "$tries" -lt 900 ] || { echo "import did not finish"; exit 1; }; \
      sleep 2; \
    done; \
    kill -TERM "$pid"; wait "$pid"; \
    test -s /app/data/gtfs.db && test ! -s /app/data/gtfs.db-wal || { echo "the database was not closed cleanly"; exit 1; }; \
    stored="$(sqlite3 /app/data/gtfs.db 'select file_hash from import_metadata')"; \
    echo "imported feed: $stored"; \
    case "$stored" in \
      "${FEED_SHA256}"*) ;; \
      *) echo "Maglev imported a different feed from the one the build script downloaded (${FEED_SHA256}): the MBTA published a new one in between. Run the build again."; exit 1 ;; \
    esac

# Stage 2: the Maglev image plus the database and the configuration.
FROM ${MAGLEV_IMAGE}
COPY --from=import --chown=maglev:maglev /app/data/gtfs.db /app/data/gtfs.db
COPY --chown=maglev:maglev config.json /app/config.json

# Which feed the database in this image holds, as infra/image/Dockerfile
# records for the Java image. A running container may have moved on from it.
ARG FEED_LAST_MODIFIED=unknown
ARG FEED_START_DATE=unknown
ARG FEED_END_DATE=unknown
ARG FEED_VERSION=unknown
LABEL org.onebusaway.mbta.feed-last-modified="${FEED_LAST_MODIFIED}" \
      org.onebusaway.mbta.feed-start-date="${FEED_START_DATE}" \
      org.onebusaway.mbta.feed-end-date="${FEED_END_DATE}" \
      org.onebusaway.mbta.feed-version="${FEED_VERSION}"

EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD wget -q -O /dev/null http://localhost:8080/healthz || exit 1