#!/bin/sh
# Daily feed check, run by the Container Apps job in the server image.
#
# Compares the feed the running server was built from (FEED_LAST_MODIFIED and
# FEED_END_DATE, set when the image is deployed) with what the MBTA is
# publishing now, and writes one status line that an alert rule reads:
#
#   OBA_FEED_STATUS {"update_available":false,"days_left":15,...}
#
# It changes nothing. Updating the server is done by Deploy.ps1.
#
# Written for the plain shell of the Maglev image (BusyBox), which has no bash.

set -u

FEED_URL="${FEED_URL:-https://cdn.mbta.com/MBTA_GTFS.zip}"
FEED_LAST_MODIFIED="${FEED_LAST_MODIFIED:-}"
FEED_END_DATE="${FEED_END_DATE:-}"

published_last_modified() {
    headers=""
    if command -v wget >/dev/null 2>&1; then
        headers="$(wget --spider --server-response --timeout=30 --tries=3 "$FEED_URL" 2>&1)"
    elif command -v curl >/dev/null 2>&1; then
        headers="$(curl --silent --head --location --max-time 30 --retry 2 "$FEED_URL")"
    fi
    printf '%s\n' "$headers" | tr -d '\r' | sed -n 's/^ *[Ll]ast-[Mm]odified: *//p' | tail -n 1
}

json_string() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# Seconds since 1970 for a date written YYYYMMDD. BusyBox and GNU date take
# the format differently.
epoch_of() {
    date -u -D %Y%m%d -d "$1" +%s 2>/dev/null || date -u -d "$1" +%s
}

published="$(published_last_modified)"

# Feed dates are service dates in Boston.
today="$(TZ=America/New_York date +%Y%m%d)"
days_left="null"
case "$FEED_END_DATE" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
        days_left=$(( ( $(epoch_of "$FEED_END_DATE") - $(epoch_of "$today") ) / 86400 ))
        ;;
esac

feed_reachable=true
update_available=false
if [ -z "$published" ]; then
    feed_reachable=false
elif [ "$published" != "$FEED_LAST_MODIFIED" ]; then
    update_available=true
fi

printf 'OBA_FEED_STATUS {"deployed_last_modified":"%s","published_last_modified":"%s","feed_reachable":%s,"update_available":%s,"feed_end_date":"%s","days_left":%s}\n' \
    "$(json_string "$FEED_LAST_MODIFIED")" "$(json_string "$published")" "$feed_reachable" "$update_available" "$(json_string "$FEED_END_DATE")" "$days_left"
