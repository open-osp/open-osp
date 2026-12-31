#!/bin/bash
# Run bin/api-scan.sh inside this deployment's db container and add the report to
# one cumulative file in the home directory of the user running it.
#
# Usage: ./openosp apiscan
#
# Exit status: 0 = all queries ran, 1 = report saved but some queries failed or were
# skipped, anything else = the scan did not run and nothing was added to the file.

set -euo pipefail
umask 077       # the reports contain staff details: readable only by this user

RESULTS="$HOME/openosp-api-scan.txt"

# chmod as well: umask does not change a file that already exists.
if ! touch "$RESULTS" || ! chmod 600 "$RESULTS"; then
    echo "ERROR: can't write to $RESULTS or make it private. Nothing was run." >&2
    exit 2
fi

# Collect the whole report first, so a failed run never leaves half a report in the file.
REPORT=$(mktemp)
trap 'rm -f "$REPORT"' EXIT

status=0
docker compose exec -T db bash bin/api-scan.sh -o - < /dev/null > "$REPORT" || status=$?

# docker compose can also exit with 1, so check that there is a report too.
if [ "$status" -gt 1 ] || [ ! -s "$REPORT" ]; then
    echo "ERROR: the scan did not run. Nothing was added to $RESULTS." >&2
    [ "$status" -gt 1 ] || status=2
    exit "$status"
fi

{
    echo "================================================================"
    echo "SCAN $(date '+%Y-%m-%d %H:%M:%S %Z')  $(hostname):$PWD"
    echo "================================================================"
    cat "$REPORT"
    echo
} >> "$RESULTS"

echo "Report added to $RESULTS"
exit "$status"
