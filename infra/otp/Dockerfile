# OpenTripPlanner with the MBTA graph built in, so the container only has to
# load it. The graph is built on this computer by
# infra/scripts/Build-TripPlannerImage.ps1; building needs about 4 GB of
# memory, serving about 1.5 GB.
ARG OTP_IMAGE_TAG=2.10.0
FROM docker.io/opentripplanner/opentripplanner:${OTP_IMAGE_TAG}

COPY otp-config.json work/graph/graph.obj /var/opentripplanner/

ARG FEED_LAST_MODIFIED=unknown
ARG FEED_END_DATE=unknown
LABEL org.onebusaway.mbta.feed-last-modified="${FEED_LAST_MODIFIED}" \
      org.onebusaway.mbta.feed-end-date="${FEED_END_DATE}"

CMD ["--load", "--serve"]
