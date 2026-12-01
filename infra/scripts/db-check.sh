#!/bin/bash
# Hourly database check, run by the Container Apps job in the server image.
#
# Signs in to the database exactly as the server does (JDBC_URL and, with
# identity sign-in, a token for the managed identity) and reads one of the
# server's tables. Writes one status line that an alert rule reads:
#
#   OBA_DB_STATUS ok api_keys=4
#   OBA_DB_STATUS failed
#
# It changes nothing.

set -uo pipefail

output="$(oba-db-check "select count(*) as api_keys from oba_user_indices" 2>&1)"
code=$?

# The driver's own words on failure; they name the server, never a secret.
printf '%s\n' "$output" | grep -vE '^(WARNING|SLF4J)' | tail -n 6

if [ "$code" -eq 0 ]; then
    keys="$(printf '%s\n' "$output" | sed -n 's/^DBCHECK row api_keys=\([0-9]*\).*/\1/p' | head -n 1)"
    echo "OBA_DB_STATUS ok api_keys=${keys:-unknown}"
else
    echo "OBA_DB_STATUS failed"
fi
exit "$code"