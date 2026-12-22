#!/bin/bash
set -euo pipefail

# Daily estimate container with a staleness guard.
#
# One container per day (naaulu-5min-<YYYYMMDD>) walks the day's 5-minute
# frames from floor(now) to 23:55, sleeping until each timestamp + 100 s
# (--delay). It NEVER backfills: every (re)launch starts at the current
# 5-minute mark, so downtime is simply lost — 35 min down = 35 min of frames
# gone, nothing recomputed.
#
# The */5 cron runs this script:
#   not running            -> launch floor(now) .. end of day
#   running, fresh output  -> nothing to do
#   running, stale output  -> wedged: kill it, then relaunch floor(now)
# Staleness = no estimate output for NAAULU_ESTIMATE_STALE_SECONDS. Output
# goes to its own per-day log (touched at launch), so the shared tick log's
# constant activity can never mask a wedge.

NAAULU_COUNTRY="${NAAULU_COUNTRY:-bel}"
NAAULU_PRODUCT="${NAAULU_PRODUCT:-eider}"
NAAULU_BUFFER="${NAAULU_BUFFER:-35km}"
# NAAULU_COUNTRY is always set above
ARCHIVE_VOLUME="${ARCHIVE_VOLUME:-naaulu-data-$NAAULU_COUNTRY}"
CACHE_VOLUME="${CACHE_VOLUME:-naaulu-cache-$NAAULU_COUNTRY}"
IMAGE="${NAAULU_LIVE_IMAGE:-git.naaulu.org/naaulu/naaulu-live:latest}"
LOG="${NAAULU_LIVE_LOG:-$HOME/.local/share/naaulu-live.log}"
STALE_SECONDS="${NAAULU_ESTIMATE_STALE_SECONDS:-600}"
SHARE_DIR="$HOME/.local/share"

# Floor a UTC instant to the current 5-minute mark as YYYYMMDDHHMM00 —
# naaulu's frame stamp. Optional argument = a time to floor (defaults to
# now). 10# forces base-10 so minute "08"/"09" is not read as octal.
floor_5min() {
    local d
    if [ $# -ge 1 ]; then d=$(date -u -d "$1"); else d=$(date -u); fi
    while [ $(( 10#$(date -u -d "$d" +%M) % 5 )) -ne 0 ]; do
        d=$(date -u -d "$d - 1 minute")
    done
    date -u -d "$d" +%Y%m%d%H%M00
}

FIRST=$(floor_5min)
DAY="${FIRST:0:8}"
NAME="naaulu-5min-$DAY"
LAST="${DAY}235500"
EST_LOG="$SHARE_DIR/naaulu-estimate-$DAY.log"

# Reap any estimate container from another day — a wedge that outlived its
# day, or a leftover from the old hourly naaulu-5min-<HH> naming. Only the
# current day's container survives; run.sh's unnamed tick containers never
# match this prefix.
for c in $(podman ps --format '{{.Names}}' 2>/dev/null || true); do
    case "$c" in
        naaulu-5min-*)
            if [ "$c" != "$NAME" ]; then
                podman rm -f "$c" >/dev/null 2>&1 || true
            fi
            ;;
    esac
done

# Wedge check for the current day's container.
if [ "$(podman inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null || true)" = "true" ]; then
    if [ -f "$EST_LOG" ]; then
        age=$(( $(date -u +%s) - $(stat -c %Y "$EST_LOG") ))
    else
        age=0
    fi
    if [ "$age" -le "$STALE_SECONDS" ]; then
        exit 0   # healthy (or too young to judge)
    fi
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] loop: $NAME wedged (${age}s without estimate output) - killing" >> "$LOG"
    podman rm -f "$NAME" >/dev/null 2>&1 || true
fi

# Launch floor(now) .. end of day (fresh start, or right after a wedge kill).
# The container is never running here (we exited above if healthy), so freeing
# the name first only clears a lingering stopped shell — never a live one.
mkdir -p "$SHARE_DIR"
touch "$EST_LOG"
podman rm -f "$NAME" >/dev/null 2>&1 || true
podman run --rm --name "$NAME" --pull=newer \
    -v "$CACHE_VOLUME":/root/.cache/naaulu \
    -v "$ARCHIVE_VOLUME":/root/.local/share/naaulu \
    "$IMAGE" \
    naaulu estimate --first "$FIRST" --last "$LAST" \
    --country "$NAAULU_COUNTRY" --buffer "$NAAULU_BUFFER" --product "$NAAULU_PRODUCT" \
    --delay 100 --log info 2>&1 | tee -a "$EST_LOG" >> "$LOG" &

# Retention: drop estimate logs older than 7 days (runs only on a launch).
find "$SHARE_DIR" -maxdepth 1 -name 'naaulu-estimate-*.log' -mtime +7 -delete 2>/dev/null || true
