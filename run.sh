#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/config.sh"

# Each key in NAAULU_NETWORK becomes its own --network flag for the gauge overlay
network_args=()
for network in $NAAULU_NETWORK; do
    network_args+=(--network "$network")
done

now=$(date -u)

# Floor to nearest 5-minute mark
floor_5min_date="$now"
while [ $(( $(date -u -d "$floor_5min_date" +"%M") % 5 )) -ne 0 ]; do
    floor_5min_date=$(date -u -d "$floor_5min_date - 1 minute")
done
floor_5min=$(date -u -d "$floor_5min_date" +"%Y%m%dT%H%M00")
floor_min=$(date -u -d "$floor_5min_date" +"%M" | sed 's/^0//')
floor_hour=$(date -u -d "$floor_5min_date" +"%H" | sed 's/^0//')

run_naaulu() {
    local name="$1"
    shift
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Starting $name..."
    if naaulu "$@" --log "$NAAULU_LOG"; then
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Completed $name"
    else
        # naaulu's exit status
        local rc=$?
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] FAILED $name (exit $rc)"
        return "$rc"
    fi
}

run_estimate() {
    run_naaulu "estimate" estimate \
        --first "$floor_5min" \
        --country "$NAAULU_COUNTRY" \
        --buffer "$NAAULU_BUFFER" \
        --product "$NAAULU_PRODUCT"
}

run_combine_hourly() {
    run_naaulu "combine-hourly" combine \
        --first "$floor_5min" \
        --country "$NAAULU_COUNTRY" \
        --duration PT1H \
        --resolution "$NAAULU_RESOLUTION_COMBINED" \
        --product "$NAAULU_PRODUCT"
}

run_combine_daily() {
    run_naaulu "combine-daily" combine \
        --first "$floor_5min" \
        --country "$NAAULU_COUNTRY" \
        --duration P1D \
        --resolution "$NAAULU_RESOLUTION_COMBINED" \
        --product "$NAAULU_PRODUCT"
}

run_plot_5min() {
    run_naaulu "plot-5min" plot \
        --first "$floor_5min" \
        --country "$NAAULU_COUNTRY" \
        --duration PT5M \
        --resolution "$NAAULU_RESOLUTION_BASE" \
        --product "$NAAULU_PRODUCT" \
        --clim 0.1 8
}

run_plot_hourly() {
    run_naaulu "plot-hourly" plot \
        --first "$floor_5min" \
        --country "$NAAULU_COUNTRY" \
        --duration PT1H \
        --resolution "$NAAULU_RESOLUTION_COMBINED" \
        --product "$NAAULU_PRODUCT" \
        "${network_args[@]}" \
        --clim 1 64
}

run_plot_daily() {
    run_naaulu "plot-daily" plot \
        --first "$floor_5min" \
        --country "$NAAULU_COUNTRY" \
        --duration P1D \
        --resolution "$NAAULU_RESOLUTION_COMBINED" \
        --product "$NAAULU_PRODUCT" \
        "${network_args[@]}" \
        --clim 1 128
}

run_clean() {
    # Everything that grows. <cache>/boundaries is baked into the image and
    # re-seeded by entrypoint.sh on every start, so it is left alone here --
    # "naaulu clean --all" would wipe it daily for a 460 MB re-copy.
    run_naaulu "clean" clean \
        --radar --gauge --precip --figure --verification --main --download
}

# Warms the OSM boundary/city cache for this run's country. Best-effort: a
# failure is logged and the run continues.
run_prefetch_boundaries() {
    local iso
    if ! iso=$(python -c "from naaulu.geography import country_code; print(country_code('$NAAULU_COUNTRY'))" 2>/dev/null); then
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Skipping boundary prefetch: cannot resolve country '$NAAULU_COUNTRY'"
        return 0
    fi
    if python /opt/naaulu/prefetch_boundaries.py "$iso" \
        --levels ADM0,ADM2,CITIES --log "$NAAULU_LOG"; then
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Boundary cache warm for $iso"
    else
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Boundary prefetch failed for $iso (non-fatal: plots fill on demand or draw gaps)"
        return 0
    fi
}

run_prune_downloads() {
    local download_dir="$HOME/.cache/naaulu/download"
    local minutes="${RETENTION_DOWNLOAD_MINUTES:-15}"

    [ -d "$download_dir" ] || return 0

    local before after
    before=$(find "$download_dir" -type f -mmin "+$minutes" 2>/dev/null | wc -l)
    if [ "$before" -gt 0 ]; then
        find "$download_dir" -type f -mmin "+$minutes" -delete
    fi
    after=$(find "$download_dir" -type f 2>/dev/null | wc -l)
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Pruned downloads older than ${minutes}m: removed $before, $after kept"
}

run_deploy() {
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Starting deploy..."
    if "$SCRIPT_DIR/deploy.sh"; then
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Completed deploy"
    else
        # deploy.sh's exit status
        local rc=$?
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] FAILED deploy (exit $rc)"
        return "$rc"
    fi
}

# Waits up to FRAME_WAIT_SECONDS for the background estimate to write this
# frame's NetCDF. Returns 1 on timeout.
wait_for_frame() {
    local ts deadline
    # floor_5min_date carries the tick's seconds; floor_5min is the frame id
    # (20261027T171000) that the filenames are built from.
    ts=${floor_5min//T/}
    deadline=$(( $(date -u +%s) + FRAME_WAIT_SECONDS ))
    while [ "$(date -u +%s)" -lt "$deadline" ]; do
        # naaulu files the tiles by date/tile/duration/resolution/product, so
        # the frame sits at some depth: `find`, not a flat glob.
        if [ -n "$(find "$HOME/.local/share/naaulu/precip" -name "${ts}.*.nc" -print -quit 2>/dev/null)" ]; then
            return 0
        fi
        sleep 5
    done
    return 1
}

# Boundary prefetch, plots, and the housekeeping that belongs to them
# (download pruning, the daily archive clean). No transfer.
run_compute() {
    run_prefetch_boundaries

    if wait_for_frame; then
        run_plot_5min
    else
        echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] WARNING: no 5-min frame ${floor_5min//T/} after ${FRAME_WAIT_SECONDS}s — skipping plot-5min (is the hourly naaulu-5min container running?)"
    fi

    if [ "$floor_min" -eq 0 ]; then
        run_combine_hourly
        run_plot_hourly
    fi

    if [ "$floor_hour" -eq 0 ] && [ "$floor_min" -eq 0 ]; then
        run_combine_daily
        run_plot_daily
    fi
}

run_housekeeping() {
    run_prune_downloads

    if [ "$floor_hour" -eq 0 ] && [ "$floor_min" -eq 0 ]; then
        run_clean
    fi
}

# No argument: full pipeline — compute, transfer, housekeeping.
if [ -z "${1:-}" ]; then
    run_compute

    run_deploy

    run_housekeeping

    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] Pipeline done"
    exit 0
fi

# Single command dispatch
case "$1" in
    estimate)        run_estimate ;;
    combine-hourly)  run_combine_hourly ;;
    combine-daily)   run_combine_daily ;;
    plot-5min)       run_plot_5min ;;
    plot-hourly)     run_plot_hourly ;;
    plot-daily)      run_plot_daily ;;
    prefetch-boundaries) run_prefetch_boundaries ;;
    clean)           run_clean ;;
    prune-downloads) run_prune_downloads ;;
    # the two halves of the split cron (see README)
    compute)         run_compute; run_housekeeping ;;
    deploy)          run_deploy ;;
    *)
        echo "Usage: $0 {compute|deploy|estimate|combine-hourly|combine-daily|plot-5min|plot-hourly|plot-daily|prefetch-boundaries|clean|prune-downloads}"
        exit 1
        ;;
esac
