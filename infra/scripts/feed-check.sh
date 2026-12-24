#!/bin/sh
# Feed check, run every six hours by the Container Apps job in the server image.
#
# The server (Maglev) fetches the MBTA's schedule feed by itself once a day.
# This asks the running server which feed it holds, downloads the feed the
# MBTA is publishing now, and writes one status line that an alert rule reads:
#
#   OBA_FEED_STATUS {"current":true,"behind_hours":0,"days_left":101,...}
#
# behind_hours is how long the server has gone without taking a feed it should
# have taken: 0 while it holds the MBTA's current feed, otherwise the hours
# since the MBTA published that feed or since the server last loaded one,
# whichever is fewer. A server that updates itself daily never passes about
# 24. The alert emails above 36 (infra/modules/app.bicep).
#
# It changes nothing.
#
# Written for the plain shell of the Maglev image (BusyBox), which has no bash
# and no jq.

set -u

FEED_URL="${FEED_URL:-https://cdn.mbta.com/MBTA_GTFS.zip}"
# The server's address, without a trailing slash.
SERVER_URL="${SERVER_URL:-}"

# The value of one string field in a line of JSON.
json_field() {
    printf '%s' "$1" | sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p"
}

json_string() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# Seconds since 1970 for a time written as in an HTTP header
# ("Tue, 22 Dec 2026 23:22:27 GMT") or as Maglev writes it
# ("2026-12-05T05:45:19.524148776Z"). Nothing if it cannot be read. BusyBox
# and GNU date take the format differently.
epoch_of() {
    case "$1" in
        '') return ;;
        *,*) date -u -D '%a, %d %b %Y %H:%M:%S' -d "$1" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null ;;
        *) date -u -D '%Y-%m-%dT%H:%M:%S' -d "${1%%.*}" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null ;;
    esac
}

now="$(date -u +%s)"

# --- The server --------------------------------------------------------------
health=""
if [ -n "$SERVER_URL" ]; then
    health="$(wget -q -O - --timeout=20 --tries=2 "$SERVER_URL/healthz?verbose=true" 2>/dev/null | tr -d '\n')"
fi
server_feed="$(json_field "$health" staticGtfsHash)"
server_loaded="$(json_field "$health" staticGtfsLastUpdated)"
expires="$(json_field "$health" feed_expires_at)"
server_reachable=false
[ -n "$server_feed" ] && server_reachable=true

# --- The MBTA's feed ---------------------------------------------------------
# Downloaded whole: the server names its feed by the SHA-256 of the file, and
# the MBTA's download server offers nothing shorter to compare with.
feed_file="$(mktemp)"
headers="$(wget --server-response --timeout=60 --tries=2 -O "$feed_file" "$FEED_URL" 2>&1)"
published_feed=""
if [ $? -eq 0 ] && [ -s "$feed_file" ]; then
    published_feed="$(sha256sum "$feed_file" | cut -d' ' -f1)"
fi
rm -f "$feed_file"
published="$(printf '%s\n' "$headers" | tr -d '\r' | sed -n 's/^ *[Ll]ast-[Mm]odified: *//p' | tail -n 1)"
feed_reachable=false
[ -n "$published_feed" ] && feed_reachable=true

# --- Compare -----------------------------------------------------------------
hours_since() {
    then="$(epoch_of "$1")"
    if [ -n "$then" ]; then echo $(( (now - then) / 3600 )); else echo null; fi
}
published_hours="$(hours_since "$published")"
loaded_hours="$(hours_since "$server_loaded")"

current=false
behind_hours=null
if [ "$server_reachable" = true ] && [ "$feed_reachable" = true ]; then
    if [ "$server_feed" = "$published_feed" ]; then
        current=true
        behind_hours=0
    elif [ "$published_hours" != null ] && [ "$loaded_hours" != null ]; then
        # A server that is updating itself has, within the past day, either
        # loaded a feed or found the MBTA's unchanged. So when it is behind,
        # the fewer of the two is how long it has failed to update.
        behind_hours="$published_hours"
        [ "$loaded_hours" -lt "$behind_hours" ] && behind_hours="$loaded_hours"
    fi
fi

days_left=null
expires_at="$(epoch_of "$expires")"
[ -n "$expires_at" ] && days_left=$(( (expires_at - now) / 86400 ))

printf 'OBA_FEED_STATUS {"server_reachable":%s,"feed_reachable":%s,"current":%s,"behind_hours":%s,"days_left":%s,"server_feed":"%s","server_feed_loaded":"%s","published_feed":"%s","published_last_modified":"%s","timetable_ends":"%s"}\n' \
    "$server_reachable" "$feed_reachable" "$current" "$behind_hours" "$days_left" \
    "$(json_string "$server_feed")" "$(json_string "$server_loaded")" "$(json_string "$published_feed")" "$(json_string "$published")" "$(json_string "$expires")"