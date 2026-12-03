# syntax=docker/dockerfile:1
#
# OpenTripPlanner with the MBTA graph built in, so the container only has to
# load it. The graph is built on this computer by
# infra/scripts/Build-TripPlannerImage.ps1; building needs about 4 GB of
# memory, serving about 1.5 GB.
#
# router-config.json is read when the container starts, not when the graph is
# built: it names the live feeds the trip planner reads while it runs (bike
# share). Changing it needs a new image but not a new graph.
ARG OTP_IMAGE_TAG=2.10.0
FROM docker.io/opentripplanner/opentripplanner:${OTP_IMAGE_TAG}

# Application Insights Java agent, the same file the API server image carries.
# It is only loaded when the container is started with
# -javaagent:/opt/appinsights/applicationinsights-agent.jar in
# JAVA_TOOL_OPTIONS (enableAppInsights in infra/otp.bicep), so by default the
# image runs exactly as it would without it.
ADD --checksum=sha256:93a70c8f5d364c7e777f6c4d1b235dba91aef8448bd3fa94359f1d7f3e2eb0ec \
    https://github.com/microsoft/ApplicationInsights-Java/releases/download/3.7.10/applicationinsights-agent-3.7.10.jar \
    /opt/appinsights/applicationinsights-agent.jar

COPY otp-config.json router-config.json work/graph/graph.obj /var/opentripplanner/

ARG FEED_LAST_MODIFIED=unknown
ARG FEED_START_DATE=unknown
ARG FEED_END_DATE=unknown
LABEL org.onebusaway.mbta.feed-last-modified="${FEED_LAST_MODIFIED}" \
      org.onebusaway.mbta.feed-start-date="${FEED_START_DATE}" \
      org.onebusaway.mbta.feed-end-date="${FEED_END_DATE}"

CMD ["--load", "--serve"]
