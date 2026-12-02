# syntax=docker/dockerfile:1
#
# OneBusAway API server for the MBTA with the schedule bundle already built in.
#
# The upstream image can build the bundle itself at start (GTFS_URL), but that
# needs about 3.5 GiB of memory for a minute or two. Building it here instead
# lets the running container be sized for serving only, makes restarts quick,
# and removes the dependency on the MBTA download server at start-up. This is
# the approach upstream describes in deployment-examples/README.md.
#
# Build with infra/scripts/Build-BundleImage.ps1, which downloads the feed into
# this folder as mbta_gtfs.zip and passes the FEED_* arguments.

ARG OBA_IMAGE_TAG=2.7.3-v1.0.0
FROM opentransitsoftwarefoundation/onebusaway-api-webapp:${OBA_IMAGE_TAG}

# Application Insights Java agent. It is only loaded when the container is
# started with JAVA_TOOL_OPTIONS=-javaagent:/opt/appinsights/applicationinsights-agent.jar,
# so the image runs unchanged without it. The folder belongs to the Tomcat user
# because the agent writes its own diagnostics log next to the jar.
ARG APPINSIGHTS_AGENT_VERSION=3.7.10
ARG APPINSIGHTS_AGENT_SHA256=93a70c8f5d364c7e777f6c4d1b235dba91aef8448bd3fa94359f1d7f3e2eb0ec
RUN mkdir -p /opt/appinsights \
 && wget -q -O /opt/appinsights/applicationinsights-agent.jar \
      "https://github.com/microsoft/ApplicationInsights-Java/releases/download/${APPINSIGHTS_AGENT_VERSION}/applicationinsights-agent-${APPINSIGHTS_AGENT_VERSION}.jar" \
 && echo "${APPINSIGHTS_AGENT_SHA256}  /opt/appinsights/applicationinsights-agent.jar" | sha256sum -c - \
 && chown -R oba_user:oba_group /opt/appinsights

# Build the bundle from the feed in the build context. First
# route_short_names.py gives a short name to the routes the MBTA publishes
# without one (subway, commuter rail, ferries), so the phone apps show
# "Orange" where they would show "Subway"; the rule lives in that file. The
# feed and the intermediate files gtfstidy leaves behind are removed in the
# same layer; the server only reads the bundle itself.
RUN --mount=type=bind,source=mbta_gtfs.zip,target=/tmp/mbta_gtfs.zip \
    --mount=type=bind,source=route_short_names.py,target=/tmp/route_short_names.py \
    mkdir -p /bundle \
 && cp /tmp/mbta_gtfs.zip /bundle/mbta_gtfs.zip \
 && python3 /tmp/route_short_names.py /bundle/mbta_gtfs.zip \
 && GTFS_URL="" GTFS_ZIP_FILENAME=mbta_gtfs.zip /oba/build_bundle.sh \
 && rm -rf /bundle/mbta_gtfs.zip /bundle/gtfs_tidied.zip /bundle/gtfs-out \
 && test -s /bundle/TransitGraph.obj

# SQL Server JDBC driver, next to the MySQL and PostgreSQL drivers the image
# already carries in each webapp. It is only used when the container is started
# with JDBC_DRIVER=com.microsoft.sqlserver.jdbc.SQLServerDriver; nothing else
# in the image is changed, so the other databases behave as before.
ARG MSSQL_JDBC_VERSION=13.6.3.jre11
ARG MSSQL_JDBC_SHA256=68d62bf746aebd53379d85d98dcf52f71c1ea959341f3e649bd15eedd43964a6
RUN wget -q -O /tmp/mssql-jdbc.jar \
      "https://repo1.maven.org/maven2/com/microsoft/sqlserver/mssql-jdbc/${MSSQL_JDBC_VERSION}/mssql-jdbc-${MSSQL_JDBC_VERSION}.jar" \
 && echo "${MSSQL_JDBC_SHA256}  /tmp/mssql-jdbc.jar" | sha256sum -c - \
 && install -m 644 /tmp/mssql-jdbc.jar "$CATALINA_HOME/webapps/ROOT/WEB-INF/lib/mssql-jdbc.jar" \
 && install -m 644 /tmp/mssql-jdbc.jar "$CATALINA_HOME/webapps/onebusaway-transit-data-federation-webapp/WEB-INF/lib/mssql-jdbc.jar" \
 && rm /tmp/mssql-jdbc.jar

# Passwordless database sign-in. Small classes that fetch a Microsoft Entra
# token for the container app's managed identity and hand it to the JDBC
# driver (see dbauth/): SqlServerManagedIdentityToken for Azure SQL Database,
# which is what infra/main.bicep deploys, and
# ManagedIdentityAuthenticationPlugin for PostgreSQL. Plus "oba-db-check",
# which signs in the same way and runs one statement. A driver loads its
# class only when the JDBC URL names it, so password sign-in is unaffected.
COPY dbauth/ /tmp/dbauth/
RUN lib="$CATALINA_HOME/webapps/ROOT/WEB-INF/lib" \
 && mkdir /tmp/dbauth/classes \
 && javac --release 8 -cp "$lib/postgresql.jar:$lib/mssql-jdbc.jar" -d /tmp/dbauth/classes /tmp/dbauth/*.java \
 && jar cf /tmp/oba-mbta-dbauth.jar -C /tmp/dbauth/classes . \
 && install -m 644 /tmp/oba-mbta-dbauth.jar "$lib/oba-mbta-dbauth.jar" \
 && install -m 644 /tmp/oba-mbta-dbauth.jar "$CATALINA_HOME/webapps/onebusaway-transit-data-federation-webapp/WEB-INF/lib/oba-mbta-dbauth.jar" \
 && printf '#!/bin/sh\nexec java -cp "%s/postgresql.jar:%s/mssql-jdbc.jar:%s/oba-mbta-dbauth.jar" org.onebusaway.mbta.dbauth.DbCheck "$@"\n' "$lib" "$lib" "$lib" > /usr/local/bin/oba-db-check \
 && chmod 755 /usr/local/bin/oba-db-check \
 && rm -rf /tmp/dbauth /tmp/oba-mbta-dbauth.jar

# Live data for the Red, Orange and Blue lines. The upstream image does not
# expose the setting that decides how long a subway vehicle's record stays
# usable, so federation-overrides.xml (which explains it) is inserted into the
# template bootstrap.sh renders at every start. The build fails if the
# template no longer has exactly one closing tag to insert before.
RUN --mount=type=bind,source=federation-overrides.xml,target=/tmp/federation-overrides.xml \
    python3 -c "p = '/oba/config/onebusaway-transit-data-federation-webapp-data-sources.xml.hbs'; s = open(p).read(); assert s.count('</beans>') == 1, p; open(p, 'w').write(s.replace('</beans>', open('/tmp/federation-overrides.xml').read() + '</beans>'))" \
 && grep -q 'blockLocationServiceImpl.statelessAvlOffset' /oba/config/onebusaway-transit-data-federation-webapp-data-sources.xml.hbs

# Which feed this image holds. The daily feed check compares these with what
# the MBTA is currently publishing.
ARG FEED_LAST_MODIFIED=unknown
ARG FEED_START_DATE=unknown
ARG FEED_END_DATE=unknown
ARG FEED_VERSION=unknown
LABEL org.onebusaway.mbta.feed-last-modified="${FEED_LAST_MODIFIED}" \
      org.onebusaway.mbta.feed-start-date="${FEED_START_DATE}" \
      org.onebusaway.mbta.feed-end-date="${FEED_END_DATE}" \
      org.onebusaway.mbta.feed-version="${FEED_VERSION}"

# Never rebuild at start: bootstrap.sh builds only when GTFS_URL is non-empty.
ENV GTFS_URL=""
