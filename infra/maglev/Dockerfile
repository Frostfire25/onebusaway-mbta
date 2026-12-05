# syntax=docker/dockerfile:1
#
# Maglev (the Go rewrite of the OneBusAway API server) for the MBTA, with the
# schedule already imported. Used by the server (infra/modules/app.bicep) and by the test app
# (infra/maglev-test.bicep).
#
# The stock Maglev image downloads the schedule and builds its SQLite database
# every time it starts on an empty disk, which takes minutes on a small
# container, and it reads the MBTA's feed as published, without the route short
# names that infra/image/route_short_names.py adds. This image carries the feed
# (short names applied by that same script) and the database built from it, so
# a start only checks that the two still match, and the container does not need
# cdn.mbta.com to start. Maglev itself is the published build, unchanged.
#
# Build with infra/scripts/Build-MaglevImage.ps1, which downloads the feed into
# this folder as mbta_gtfs.zip and passes route_short_names.py in as the build
# context "shortnames". By hand:
#
#   docker build --build-context shortnames=infra/image -t oba-mbta-maglev:local infra/maglev

# Maglev publishes one image per commit and no usable version tags ("latest" is
# the 0.1.1 build from February 2026), so the commit tag is pinned together
# with its digest. To move to a newer build, change both.
ARG MAGLEV_IMAGE=opentransitsoftwarefoundation/maglev:sha-0772fd4c52488905d888549073b7765b805a000b@sha256:823b116f32f45c9282913ea177073e339446b76cf200775144fc5badb9bfd39d

# Stage 1: give the feed its short names, then run Maglev once so that it
# imports the feed, and stop it cleanly. A clean stop folds the write-ahead log
# into gtfs.db, which is then complete by itself. Maglev recognises the
# database later by the feed's hash and its path, so both must be the same here
# and in the final image.
FROM ${MAGLEV_IMAGE} AS import
USER root
RUN apk add --no-cache python3
COPY --chown=maglev:maglev mbta_gtfs.zip /app/feed/mbta_gtfs.zip
RUN --mount=type=bind,from=shortnames,source=route_short_names.py,target=/tmp/route_short_names.py \
    python3 /tmp/route_short_names.py /app/feed/mbta_gtfs.zip \
 && chown maglev:maglev /app/feed/mbta_gtfs.zip
USER maglev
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

# Stage 2: the published image plus the feed, its database and the configuration.
FROM ${MAGLEV_IMAGE}
COPY --from=import --chown=maglev:maglev /app/feed/mbta_gtfs.zip /app/feed/mbta_gtfs.zip
COPY --from=import --chown=maglev:maglev /app/data/gtfs.db /app/data/gtfs.db
COPY --chown=maglev:maglev config.json /app/config.json

# Which feed this image holds, as infra/image/Dockerfile records for the Java image.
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
