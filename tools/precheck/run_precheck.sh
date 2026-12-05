#!/usr/bin/env bash
# run_precheck.sh: run the Tiny Tapeout precheck (tt/precheck/precheck.py) on the final GDS of a finished run,
# inside a local image that is the LibreLane image plus gdstk, numpy and yowasp-yosys (see Dockerfile in this directory).
# The finished run is only READ: every copy, report and log goes to the output directory.
#
# Usage: run_precheck.sh <run-dir | gds-file> [<out-dir>]
#   <run-dir>   a finished run, <working-copy>/runs/<tag>, holding final/gds/<top>.gds, final/lef/<top>.lef, final/nl/<top>.nl.v;
#               <working-copy> holds info.yaml. Or the path of final/gds/<top>.gds itself. The working copy may be the project root
#               (a main-tree run, runs/<tag>).
#   <out-dir>   where everything is written (default: runs/precheck/<tag>/ under the project root).
#               Refused (exit 2, nothing created) when it lies inside the run directory, when it contains the run directory, or
#               when it exists, is not empty and is not an earlier output directory of this script (has precheck/precheck.py
#               and submission/). Only the entries this script makes are removed from an earlier output directory.
# What it builds in <out-dir> (the layout the Tiny Tapeout flow gives the precheck, see create_tt_submission in tt/project.py):
#   info.yaml                 copy of the working copy's info.yaml (precheck.py looks for it in the parent directories of the GDS)
#   submission/<top>.{gds,lef,v}   copies of final/gds, final/lef and final/nl/<top>.nl.v (netlist type "nl" for ihp-sg13cmos5l, tt/tech.py)
#   precheck/, tech/          copies of tt/precheck and tt/tech (precheck.py writes reports/ next to itself and reads ../tech/<tech>/def);
#                             precheck/reports/ is emptied after the copy so that no stale result file can be taken for this run's
#   results.md, results.xml   the precheck's own result table (copied from precheck/reports/ after the run)
#   precheck.log, mem.log, time.txt, home/   container output, memory and CPU log, timing and checksums, HOME of the container user
# Exit status:
#   0    every check passed
#   1    at least one check failed, or precheck.py stopped without a table (assertion, traceback); the message says which
#   2    bad arguments, missing input, refused output directory
#   3    image build failed
#   4    available memory under MIN_START_MB at the start
#   5    time limit reached: the script stopped its own container by its exact id (PRECHECK_TIMEOUT_MIN)
#   130  the script got INT or TERM: it stopped its own container (exact id) and its own memory watcher (exact PID), then exited
#   125-127  from docker itself: 125 the docker command failed (daemon, option), 126 the command in the container is not executable,
#            127 command not found in the image
#   137  the container was killed from outside (memwatch under 1,000 MB host memory, the kernel OOM killer, a docker kill by someone
#        else); the message names memwatch when mem.log holds its LOW-MEMORY line
# Environment: PRECHECK_IMAGE (default protemu-precheck:3.1.0.dev4), PDK (ihp-sg13cmos5l), PDK_BASE (default $PDK_ROOT; the PDK store that is mounted read-only),
#   PDK_VERSION_DIR (the directory that directly contains ihp-sg13cmos5l/; default: PDK_BASE itself, or the first ciel version under it),
#   TT_DIR (default: the project's tt/ checkout), INFO_YAML (default: <working-copy>/info.yaml), NETLIST_TYPE (nl),
#   MIN_START_MB (4000), PRECHECK_TIMEOUT_MIN (45; 0 = no limit).
# Versions: the image has KLayout 0.30.12, Magic 8.3.677, Python 3.13, gdstk 0.9.56, numpy 2.3.5. The real submission precheck uses
# tt/precheck/default.nix (KLayout 0.30.8) and requirements.txt (Python 3.11, gdstk 0.9.52, numpy 1.26.4); see tools/README.md.
set -u

HERE=$(dirname "$(realpath "$0")")
TOOLS=$(dirname "$HERE")
ROOT=$(dirname "$TOOLS")
if [ $# -lt 1 ] || [ $# -gt 2 ]; then
    echo "usage: run_precheck.sh <run-dir | gds-file> [<out-dir>]" >&2
    exit 2
fi
ARG=$(realpath "$1")

IMAGE=${PRECHECK_IMAGE:-protemu-precheck:3.1.0.dev4}
PDK=${PDK:-ihp-sg13cmos5l}
PDK_BASE=${PDK_BASE:-${PDK_ROOT:-}}
if [ -z "$PDK_BASE" ]; then
    echo "set PDK_ROOT (or PDK_BASE) to the PDK store: the directory that holds $PDK/, or a ciel store" >&2
    exit 2
fi
if [ -z "${PDK_VERSION_DIR:-}" ]; then
    if [ -d "$PDK_BASE/$PDK" ]; then
        PDK_VERSION_DIR=$PDK_BASE
    else
        PDK_VERSION_DIR=$(ls -d "$PDK_BASE"/ciel/*/versions/*/"$PDK" 2> /dev/null | head -n 1)
        PDK_VERSION_DIR=${PDK_VERSION_DIR%/"$PDK"}
    fi
fi
TT_DIR=${TT_DIR:-$ROOT/tt}
NETLIST_TYPE=${NETLIST_TYPE:-nl}
MIN_START_MB=${MIN_START_MB:-4000}
LIMIT_MIN=${PRECHECK_TIMEOUT_MIN:-45}

case "$LIMIT_MIN" in
    ''|*[!0-9]*)
        echo "PRECHECK_TIMEOUT_MIN must be a whole number of minutes (0 = no limit), got '$LIMIT_MIN'" >&2
        exit 2
        ;;
esac

# run directory and GDS
if [ -f "$ARG" ]; then
    GDS=$ARG
    RUN=$(dirname "$(dirname "$(dirname "$GDS")")")
else
    RUN=$ARG
    GDS=$(ls "$RUN"/final/gds/*.gds 2>/dev/null | head -n 1)
fi
if [ -z "${GDS:-}" ] || [ ! -f "$GDS" ]; then
    echo "no final GDS: expected $RUN/final/gds/<top>.gds" >&2
    exit 2
fi
TOP=$(basename "$GDS" .gds)
TAG=$(basename "$RUN")
WORK=$(dirname "$(dirname "$RUN")")
INFO=${INFO_YAML:-$WORK/info.yaml}
LEF="$RUN/final/lef/$TOP.lef"
NETLIST="$RUN/final/$NETLIST_TYPE/$TOP.$NETLIST_TYPE.v"
for f in "$INFO" "$LEF" "$NETLIST" "$TT_DIR/precheck/precheck.py" "$TT_DIR/tech/$PDK/def"; do
    if [ ! -e "$f" ]; then
        echo "missing $f" >&2
        exit 2
    fi
done
if [ ! -d "$PDK_VERSION_DIR/$PDK" ]; then
    echo "PDK_ROOT for the precheck must directly contain $PDK/: $PDK_VERSION_DIR does not" >&2
    exit 2
fi

# output directory: decided before anything is created. The finished run is never written to.
OUT=$(realpath -m "${2:-$ROOT/runs/precheck/$TAG}")
case "$OUT/" in
    "$RUN"/*)
        echo "output directory $OUT lies inside the run directory $RUN; a finished run is only read, give another directory" >&2
        exit 2
        ;;
esac
case "$RUN/" in
    "$OUT"/*)
        echo "output directory $OUT contains the run directory $RUN; give a directory of its own" >&2
        exit 2
        ;;
esac
if [ -e "$OUT" ] && [ ! -d "$OUT" ]; then
    echo "output path $OUT exists and is not a directory" >&2
    exit 2
fi
if [ -d "$OUT" ] && [ -n "$(ls -A "$OUT")" ] && { [ ! -f "$OUT/precheck/precheck.py" ] || [ ! -d "$OUT/submission" ]; }; then
    echo "output directory $OUT is not empty and is not an earlier output directory of this script (no precheck/precheck.py and submission/); give a new or empty directory" >&2
    exit 2
fi

if ! docker image inspect "$IMAGE" > /dev/null 2>&1; then
    echo "building $IMAGE from $HERE/Dockerfile"
    docker build -t "$IMAGE" "$HERE" || exit 3
fi

avail=$(free -m | awk '/^Mem:/ {print $7}')
if [ "$avail" -lt "$MIN_START_MB" ]; then
    echo "available memory ${avail} MB is under ${MIN_START_MB} MB, not starting" >&2
    exit 4
fi

# fresh copies (only this script's own entries of the output directory are removed; home/ is kept: it holds the yowasp cache)
mkdir -p "$OUT" || exit 2
rm -rf "$OUT/submission" "$OUT/precheck" "$OUT/tech" "$OUT/logs" "$OUT/info.yaml" "$OUT/results.md" "$OUT/results.xml" "$OUT/mem.log" "$OUT/time.txt" "$OUT/precheck.log"
mkdir -p "$OUT/submission" "$OUT/logs" "$OUT/home"
cp "$INFO" "$OUT/info.yaml"
cp "$GDS" "$OUT/submission/$TOP.gds"
cp "$LEF" "$OUT/submission/$TOP.lef"
cp "$NETLIST" "$OUT/submission/$TOP.v"
cp -a "$(realpath "$TT_DIR")/precheck" "$(realpath "$TT_DIR")/tech" "$OUT/"
# a result file that happens to sit in tt/precheck/reports/ must not be taken for this run's: empty the copy (tt/ itself is not written)
find "$OUT/precheck/reports" -type f ! -name .gitignore -delete

CNAME="protemu-precheck-$$-$(date +%s)"
# on INT or TERM: stop only this script's own container (exact id) and its own memory watcher (exact PID)
watch_pid=""
trap 'cid=$(docker inspect --format "{{.Id}}" "$CNAME" 2>/dev/null); if [ -n "$cid" ]; then docker kill "$cid" > /dev/null 2>&1; fi; if [ -n "$watch_pid" ]; then kill "$watch_pid" 2> /dev/null; fi; exit 130' INT TERM

"$TOOLS/memwatch.sh" "$OUT" "$OUT/mem.log" 20 1000 &
watch_pid=$!

t0=$(date +%s)
docker run --rm --name "$CNAME" --user 1000:1000 \
    -v "$OUT:$OUT" -v "$PDK_BASE:$PDK_BASE:ro" \
    -e HOME="$OUT/home" -e PDK_ROOT="$PDK_VERSION_DIR" -e PDK="$PDK" \
    -w "$OUT/precheck" "$IMAGE" \
    python3 precheck.py --gds "$OUT/submission/$TOP.gds" --tech "$PDK" > "$OUT/precheck.log" 2>&1 &
run_pid=$!

timed_out=0
if [ "$LIMIT_MIN" -gt 0 ]; then
    deadline=$((t0 + LIMIT_MIN * 60))
    while kill -0 "$run_pid" 2> /dev/null; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            cid=$(docker inspect --format '{{.Id}}' "$CNAME" 2> /dev/null)
            if [ -n "$cid" ]; then
                docker kill "$cid" > /dev/null 2>&1
            fi
            timed_out=1
            break
        fi
        sleep 5
    done
fi
wait "$run_pid"
rc=$?
t1=$(date +%s)

# stop the watcher this script started (exact PID; touching its stop file is not enough when another watcher of the same directory starts at once)
kill "$watch_pid" 2> /dev/null
wait "$watch_pid" 2> /dev/null
cp "$OUT/precheck/reports/results.md" "$OUT/precheck/reports/results.xml" "$OUT/" 2> /dev/null

status=$rc
if [ "$timed_out" -eq 1 ]; then
    status=5
fi
{
    echo "tag=$TAG"
    echo "gds=$GDS"
    echo "image=$IMAGE"
    echo "image_id=$(docker image inspect --format '{{.Id}}' "$IMAGE" 2> /dev/null)"
    echo "script_sha256=$(sha256sum "$HERE/run_precheck.sh" | cut -d' ' -f1)"
    echo "dockerfile_sha256=$(sha256sum "$HERE/Dockerfile" | cut -d' ' -f1)"
    echo "start=$(date -d "@$t0" +%FT%T)"
    echo "end=$(date -d "@$t1" +%FT%T)"
    echo "wall_seconds=$((t1 - t0))"
    echo "timeout_min=$LIMIT_MIN"
    echo "timed_out=$timed_out"
    echo "container_exit=$rc"
    echo "precheck_exit=$status"
    echo "min_avail_mb=$(awk '$3 ~ /^[0-9]+$/ {print $3}' "$OUT/mem.log" | sort -n | head -1)"
    echo "peak_container_mem_mib=$(awk '$5 ~ /iB$/ {n = $5; u = $5; sub(/[A-Za-z]+/, "", n); sub(/[0-9.]+/, "", u); n = n + 0; if (u == "GiB") n *= 1024; else if (u == "KiB") n /= 1024; if (n > m) m = n} END {printf "%d", m}' "$OUT/mem.log")"
    echo "peak_container_cpu_pct=$(awk '$6 ~ /%$/ {c = $6; sub(/%/, "", c); if (c + 0 > m) m = c + 0} END {printf "%d", m}' "$OUT/mem.log")"
} > "$OUT/time.txt"
cat "$OUT/time.txt"

if [ -f "$OUT/results.md" ]; then
    cat "$OUT/results.md"
    echo
else
    echo -n "no result table: "
    if [ "$timed_out" -eq 1 ]; then
        echo "the time limit of ${LIMIT_MIN} min was reached and the script killed its own container ($CNAME) by its id; precheck.py had not finished."
        echo "A stalled KLayout rule deck looks like this: the last log line is a 'Starting ...' line of the deck (a known case: 'Starting IHP-SG13CMOS5L DRC connectivity setup' on a layout with no Metal1res shape, GDS layer 8/29, as a layout without an SRAM macro has; see tools/README.md). Raise PRECHECK_TIMEOUT_MIN (0 = no limit) only if the layout is known to be slow."
    elif [ "$rc" -eq 137 ] && grep -q LOW-MEMORY "$OUT/mem.log"; then
        echo "the container was killed by memwatch.sh because host memory fell under 1,000 MB (exit 137); other jobs on the host are using the memory."
    elif [ "$rc" -eq 137 ]; then
        echo "the container was killed from outside the script (exit 137: the kernel OOM killer, or a docker kill by someone else)."
    elif [ "$rc" -ge 125 ] && [ "$rc" -le 127 ]; then
        echo "docker could not run the container (exit $rc: 125 the docker command failed, 126 command not executable, 127 command not found in the image)."
    elif grep -q "^AssertionError" "$OUT/precheck.log"; then
        echo "precheck.py stopped at its assertion that top_module of info.yaml equals the GDS file name (info.yaml: $INFO, GDS: $TOP.gds)."
    else
        echo "precheck.py ended with exit $rc and no table (a traceback or an error before the checks)."
    fi
    echo "end of $OUT/precheck.log:"
    tail -n 8 "$OUT/precheck.log"
fi
exit "$status"
