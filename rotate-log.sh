#!/bin/bash
# Daily rotation for the naaulu-live pipeline log.
#
#   rotate-log.sh <logfile> [keep]
#
# Snapshots the active log into numbered files (<logfile>.1 … <logfile>.N-1)
# and truncates the active one, keeping `keep` days in total (active file
# included: keep=5 → active + .1 + .2 + .3 + .4).
#
# The active file is truncated, never renamed: cron starts every tick with
# `>> logfile`, so the writing shell holds the file open — a rename would
# silently redirect all further appends to the old inode.
set -euo pipefail

log="${1:?usage: rotate-log.sh <logfile> [keep]}"
keep="${2:-5}"

[ -f "$log" ] || exit 0

# Drop the oldest snapshot that would overflow the budget, then shift up.
if [ "$keep" -gt 1 ]; then
    rm -f "$log.$((keep - 1))"
    for ((i = keep - 2; i >= 1; i--)); do
        if [ -f "$log.$i" ]; then
            mv -f "$log.$i" "$log.$((i + 1))"
        fi
    done
    cp -f "$log" "$log.1"
else
    rm -f "$log".[0-9]*
fi

: > "$log"
