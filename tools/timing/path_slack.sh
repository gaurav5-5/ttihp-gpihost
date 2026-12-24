#!/usr/bin/env bash
# path_slack.sh: worst setup and hold slack of a finished layout run, split by the kind of cell a path ends at.
#
# Usage: path_slack.sh <run-directory> [output-directory]
#   <run-directory>     a LibreLane run with post-layout timing, for example <working-copy>/runs/<run-tag>
#   [output-directory]  default: <run-directory>/path_slack
#
# Why: a latch path that borrows time reports slack 0, so the worst setup slack in the flow's own report hides the
# flip-flop paths. This query lists every endpoint class by itself, and the hold slack through the write-data delay cells.
#
# Environment: PDK_ROOT (required: the directory of the PDK store the run used), LIBRELANE_IMAGE, MIN_AVAIL_MB.
# The run directory is only read. Three corners run at the same time (docker, about 2 GB of memory each).
set -u

HERE=$(dirname "$(realpath "$0")")
RUN=$(realpath "$1")
OUT=${2:-$RUN/path_slack}
IMAGE=${LIBRELANE_IMAGE:-ghcr.io/librelane/librelane:3.1.0.dev4}
MIN_AVAIL_MB=${MIN_AVAIL_MB:-7000}

if [ -z "${PDK_ROOT:-}" ]; then
    echo "path_slack.sh: set PDK_ROOT to the directory of the PDK store" >&2
    exit 2
fi
spef=$(ls "$RUN"/*-openroad-rcx/nom/*.nom.spef 2>/dev/null | head -1)
if [ -z "$spef" ]; then
    echo "path_slack.sh: no extracted wires (*-openroad-rcx/nom/*.nom.spef) in $RUN" >&2
    exit 2
fi
avail=$(free -m | awk '/^Mem:/ {print $7}')
if [ "$avail" -lt "$MIN_AVAIL_MB" ]; then
    echo "path_slack.sh: ${avail} MB available, ${MIN_AVAIL_MB} MB needed" >&2
    exit 4
fi
mkdir -p "$OUT"
OUT=$(realpath "$OUT")

# The run's files name the working copy and the PDK by absolute path, so both are mounted at the same place.
work=$(dirname "$(dirname "$RUN")")
pids=""
for corner in nom_slow_1p08V_125C nom_typ_1p20V_25C nom_fast_1p32V_m40C; do
    docker run --rm -u "$(id -u):$(id -g)" -v "$work:$work:ro" -v "$PDK_ROOT:$PDK_ROOT:ro" -v "$HERE:$HERE:ro" -v "$OUT:$OUT" \
        -e STA_RUN="$RUN" -e STA_CORNER="$corner" -e STA_SPEF="$spef" \
        --entrypoint sta "$IMAGE" -no_splash -exit "$HERE/path_slack.tcl" > "$OUT/$corner.log" 2>&1 &
    pids="$pids $!"
done
rc=0
for pid in $pids; do
    if ! wait "$pid"; then
        rc=1
    fi
done
for corner in nom_slow_1p08V_125C nom_typ_1p20V_25C nom_fast_1p32V_m40C; do
    echo "== $corner"
    if grep -q '^DONE' "$OUT/$corner.log"; then
        grep -E '^(SETUP|HOLD)' "$OUT/$corner.log"
    else
        echo "FAIL: the query did not finish, see $OUT/$corner.log"
        rc=1
    fi
done
exit "$rc"
