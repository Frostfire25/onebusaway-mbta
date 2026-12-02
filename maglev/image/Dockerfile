# syntax=docker/dockerfile:1
#
# Maglev for the MBTA with the schedule already imported.
#
# The stock Maglev image downloads the schedule and builds its SQLite database
# every time it starts on an empty disk, which takes minutes on a small
# container, and it reads the MBTA's feed as published, without the route short
# names that infra/image/route_short_names.py adds. This image carries the feed
# (short names already applied) and the database built from it, so a start only
# checks that the two still match, and it does not need cdn.mbta.com to start.
#
# Build context: this folder plus mbta_gtfs.zip, the feed to bake in. See
# ../README.md for the commands. Nothing here is deployed anywhere.

ARG MAGLEV_IMAGE=opentransitsoftwarefoundation/maglev:sha-e3336f38f84ed7b9661dacf059160021959c841c

# Stage 1: run Maglev once so that it imports the feed, then stop it cleanly.
# A clean stop folds the write-ahead log into gtfs.db, which is then complete
# by itself. Maglev recognises the database later by the feed's hash and its
# path, so both must be the same here and in the final image.
FROM ${MAGLEV_IMAGE} AS import
COPY --chown=maglev:maglev mbta_gtfs.zip /app/feed/mbta_gtfs.zip
COPY --chown=maglev:maglev config.json /app/config.json
RUN GTFS_PROTECTED_API_KEYS=build-only ./maglev -f config.json > /tmp/import.log 2>&1 & pid=$!; \
    tries=0; \
    until wget -q -O - http://localhost:8080/healthz 2>/dev/null | grep -q '"ok"'; do \
      kill -0 "$pid" 2>/dev/null || { tail -n 30 /tmp/import.log; exit 1; }; \
      tries=$((tries + 1)); [ "$tries" -lt 900 ] || { echo "import did not finish"; exit 1; }; \
      sleep 2; \
    done; \
    kill -TERM "$pid"; wait "$pid"; \
    test -s /app/data/gtfs.db && test ! -s /app/data/gtfs.db-wal

# Stage 2: the stock image plus the feed, its database and the configuration.
FROM ${MAGLEV_IMAGE}
COPY --from=import --chown=maglev:maglev /app/feed/mbta_gtfs.zip /app/feed/mbta_gtfs.zip
COPY --from=import --chown=maglev:maglev /app/data/gtfs.db /app/data/gtfs.db
COPY --chown=maglev:maglev config.json /app/config.json

# Which feed this image holds, as infra/image/Dockerfile records for the Java image.
ARG FEED_LAST_MODIFIED=unknown
ARG FEED_VERSION=unknown
LABEL org.onebusaway.mbta.feed-last-modified="${FEED_LAST_MODIFIED}" \
      org.onebusaway.mbta.feed-version="${FEED_VERSION}"

EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD wget -q -O /dev/null http://localhost:8080/healthz || exit 1
