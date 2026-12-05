#!/usr/bin/env bash
# harden_timed.sh: run the Tiny Tapeout hardening flow on a working copy, timed and memory-watched.
#
# Usage: harden_timed.sh <working-copy> <run-tag> [extra librelane arguments...]
#   <working-copy>  project root holding info.yaml, src/ and tt/ (tt may be a symlink)
#   <run-tag>       run directory name: output goes to <working-copy>/runs/<run-tag>
#   extra arguments are passed to librelane, for example:
#     -c CLOCK_PERIOD=16.67 --to OpenROAD.STAPostPNR
#
# Environment: PDK_ROOT (required: the directory of the PDK store), PDK (default ihp-sg13cmos5l),
# VENV (default: .venv of this repository), MIN_AVAIL_MB, WATCH_INTERVAL.
# The librelane command line is the one tt_tool.py --harden builds, except for the run tag,
# a bind mount for the real tt directory, and the extra arguments.
# Logs: <working-copy>/logs/<run-tag>.{flow.log,mem.log,time.txt}
set -u

HERE=$(dirname "$(realpath "$0")")
WORK=$(realpath "$1")
TAG=$2
shift 2

export PDK=${PDK:-ihp-sg13cmos5l}
if [ -z "${PDK_ROOT:-}" ]; then
    echo "harden_timed.sh: set PDK_ROOT to the directory of the PDK store" >&2
    exit 2
fi
export PDK_ROOT
VENV=${VENV:-$(dirname "$HERE")/.venv}
MIN_AVAIL_MB=${MIN_AVAIL_MB:-1000}
WATCH_INTERVAL=${WATCH_INTERVAL:-20}

# preflight: wait for memory, up to five checks one minute apart
tries=0
avail=$(free -m | awk '/^Mem:/ {print $7}')
while [ "$avail" -lt 4000 ]; do
    tries=$((tries + 1))
    if [ "$tries" -ge 5 ]; then
        echo "available memory ${avail} MB stayed under 4000 MB, not starting" >&2
        exit 4
    fi
    sleep 60
    avail=$(free -m | awk '/^Mem:/ {print $7}')
done
if [ ! -e "$WORK/tt/tt_tool.py" ] || [ ! -e "$WORK/info.yaml" ]; then
    echo "$WORK is not a Tiny Tapeout working copy (needs info.yaml and tt/)" >&2
    exit 2
fi
mkdir -p "$WORK/logs" "$WORK/runs"
export PATH="$VENV/bin:$PATH"
cd "$WORK" || exit 2

# user config (writes src/user_config.json and src/config_merged.json)
python tt/tt_tool.py --pdk "$PDK" --create-user-config || exit 2

# memory watcher
"$HERE/memwatch.sh" "$WORK" "$WORK/logs/$TAG.mem.log" "$WATCH_INTERVAL" "$MIN_AVAIL_MB" &
watch_pid=$!

# flow
rm -rf "runs/$TAG"
mkdir -p "runs/$TAG"
t0=$(date +%s)
python -m librelane -m "$(realpath tt)" --pdk-root "$PDK_ROOT" --docker-no-tty --dockerized \
    --pdk-root "$PDK_ROOT" --pdk "$PDK" --run-tag "$TAG" --force-run-dir "runs/$TAG" \
    --hide-progress-bar "$@" src/config_merged.json > "logs/$TAG.flow.log" 2>&1 < /dev/null
rc=$?
t1=$(date +%s)

# wrap up
touch "$WORK/logs/.memwatch_stop"
wait "$watch_pid"
watch_rc=$?
{
    echo "tag=$TAG"
    echo "extra_args=$*"
    echo "start=$(date -d "@$t0" +%FT%T)"
    echo "end=$(date -d "@$t1" +%FT%T)"
    echo "wall_seconds=$((t1 - t0))"
    echo "librelane_exit=$rc"
    echo "memwatch_exit=$watch_rc"
    echo "min_avail_mb=$(awk '$3 ~ /^[0-9]+$/ {print $3}' "logs/$TAG.mem.log" | sort -n | head -1)"
    echo "run_dir_size=$(du -sh "runs/$TAG" | cut -f1)"
} > "logs/$TAG.time.txt"
cat "logs/$TAG.time.txt"
exit "$rc"
