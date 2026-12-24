# The daily refresh job's image: the trip planner's base image (the same
# OpenTripPlanner and the same configuration that serve), plus what the job
# needs to make and publish a new graph. Built in the registry by
# infra/scripts/Deploy-TripPlannerRefresh.ps1, which gathers these files and
# the street extract into one folder first.
ARG BASE_IMAGE
FROM ${BASE_IMAGE}

RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 tzdata ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

# crane adds a layer to an image in a registry without Docker.
RUN curl --fail --silent --show-error --location --output /tmp/crane.tar.gz \
      https://github.com/google/go-containerregistry/releases/download/v0.22.1/go-containerregistry_Linux_x86_64.tar.gz \
 && echo "0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0  /tmp/crane.tar.gz" | sha256sum --check - \
 && tar -xzf /tmp/crane.tar.gz -C /usr/local/bin crane \
 && rm /tmp/crane.tar.gz

# Streets of the MBTA area, made by infra/scripts/Build-TripPlannerImage.ps1.
COPY boston.osm.pbf /opt/refresh/boston.osm.pbf
COPY refresh.py route_short_names.py /opt/refresh/

ENTRYPOINT ["python3", "-u", "/opt/refresh/refresh.py"]
CMD []
