#!/usr/bin/env bash
# memwatch.sh: log host memory and the LibreLane container's usage while a hardening run is active.
#
# Usage: memwatch.sh <working-copy> <log-file> [interval-s (20)] [min-available-MB (1000)]
#
# Runs until <working-copy>/logs/.memwatch_stop exists. Each sample is one line:
#   epoch iso-time avail_mb swap_used_mb container_mem container_cpu newest-step-dir
# The container is the one that has <working-copy> bind-mounted. If available host memory
# falls below the minimum, that container (and nothing else) is killed and the watcher exits 3.
set -u

WORK=$(realpath "$1")
LOG=$2
INTERVAL=${3:-20}
MIN_MB=${4:-1000}
STOP_FILE="$WORK/logs/.memwatch_stop"

mkdir -p "$WORK/logs"
rm -f "$STOP_FILE"
while [ ! -e "$STOP_FILE" ]; do
    avail=$(free -m | awk '/^Mem:/ {print $7}')
    swap=$(free -m | awk '/^Swap:/ {print $3}')
    cid=""
    for c in $(docker ps -q); do
        if docker inspect --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' "$c" | grep -qx "$WORK"; then
            cid=$c
        fi
    done
    stats="- -"
    if [ -n "$cid" ]; then
        stats=$(docker stats --no-stream --format '{{.MemUsage}} {{.CPUPerc}}' "$cid" | awk '{print $1, $4}')
    fi
    step=$(ls -1dt "$WORK"/runs/*/[0-9][0-9]-* 2>/dev/null | head -1)
    echo "$(date +%s) $(date +%FT%T) $avail $swap $stats $(basename "${step:-none}")" >> "$LOG"
    if [ "$avail" -lt "$MIN_MB" ]; then
        echo "$(date +%s) $(date +%FT%T) LOW-MEMORY avail=${avail}MB below ${MIN_MB}MB, killing container ${cid:-none}" >> "$LOG"
        if [ -n "$cid" ]; then
            docker kill "$cid" >> "$LOG" 2>&1
        fi
        exit 3
    fi
    sleep "$INTERVAL"
done
rm -f "$STOP_FILE"
