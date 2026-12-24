# syntax=docker/dockerfile:1
#
# OpenTripPlanner with the MBTA graph built in, so the container only has to
# load it. Building the graph needs about 4 GB of memory, serving about 1.5 GB.
#
# Two things build from this file:
#   - infra/scripts/Build-TripPlannerImage.ps1, on this computer: the whole
#     file, with the graph it has just built.
#   - infra/scripts/Deploy-TripPlannerRefresh.ps1: only the first stage
#     (--target base), pushed as oba-mbta-otp-base. The daily refresh job adds
#     each new graph to that image, so both ways give the same result.
#
# router-config.json is read when the container starts, not when the graph is
# built: it names the live feeds the trip planner reads while it runs (bike
# share). Changing it needs a new image but not a new graph.
ARG OTP_IMAGE_TAG=2.10.0

# --- Everything but the graph -----------------------------------------------
FROM docker.io/opentripplanner/opentripplanner:${OTP_IMAGE_TAG} AS base

# Application Insights Java agent, the same file the API server image carries.
# It is only loaded when the container is started with
# -javaagent:/opt/appinsights/applicationinsights-agent.jar in
# JAVA_TOOL_OPTIONS (enableAppInsights in infra/otp.bicep), so by default the
# image runs exactly as it would without it. The checksum is checked in a
# step of its own because the registry's builder has no ADD --checksum.
ADD https://github.com/microsoft/ApplicationInsights-Java/releases/download/3.7.10/applicationinsights-agent-3.7.10.jar \
    /opt/appinsights/applicationinsights-agent.jar
RUN echo "93a70c8f5d364c7e777f6c4d1b235dba91aef8448bd3fa94359f1d7f3e2eb0ec  /opt/appinsights/applicationinsights-agent.jar" | sha256sum --check -

COPY otp-config.json router-config.json /var/opentripplanner/

CMD ["--load", "--serve"]

# --- The graph ----------------------------------------------------------------
FROM base

COPY work/graph/graph.obj /var/opentripplanner/

# The refresh job writes the same labels on the images it makes.
ARG FEED_LAST_MODIFIED=unknown
ARG FEED_START_DATE=unknown
ARG FEED_END_DATE=unknown
LABEL org.onebusaway.mbta.feed-last-modified="${FEED_LAST_MODIFIED}" \
      org.onebusaway.mbta.feed-start-date="${FEED_START_DATE}" \
      org.onebusaway.mbta.feed-end-date="${FEED_END_DATE}" \
      org.onebusaway.mbta.route-short-names="yes"
