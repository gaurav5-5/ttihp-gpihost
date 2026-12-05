#!/usr/bin/env bash
# check_antenna.sh: the antenna gate for a finished (or stopped) LibreLane run. The Tiny Tapeout precheck has no antenna check for
# ihp-sg13cmos5l (tt/precheck/precheck.py lines 599-603: gf180mcuD only) and the Classic flow does not stop on antenna violations,
# so this is the only place where "0 antenna violations at sign-off" is measured.
#
# Usage: check_antenna.sh <run-dir>
#   <run-dir>  <working-copy>/runs/<tag>
# Reads (never writes) antenna__violating__nets and antenna__violating__pins from <run-dir>/final/metrics.json, and cross-checks them
# against the newest antenna check step of the run (<NN>-openroad-checkantennas*/or_metrics_out.json). When final/metrics.json is
# missing or has no such key, the step file is the source. Prints both numbers and the file they came from.
# Exit status: 0 both numbers are 0; 1 at least one is not 0; 2 bad input, missing data, a number that is not an integer, final/metrics.json
# and the newest check step disagree, or the newest antenna check ran before the last detailed routing (its numbers do not describe the
# routed layout).
set -u

if [ $# -ne 1 ]; then
    echo "usage: check_antenna.sh <run-dir>" >&2
    exit 2
fi
RUN=$1
KEY_N=antenna__violating__nets
KEY_P=antenna__violating__pins

if [ ! -d "$RUN" ]; then
    echo "not a directory: $RUN" >&2
    exit 2
fi
RUN=$(realpath "$RUN")
if ! command -v jq > /dev/null 2>&1; then
    echo "jq is needed and was not found" >&2
    exit 2
fi

# newest antenna check step (steps are numbered NN-...; the newest has the highest number)
STEP_DIR=$(ls -d "$RUN"/[0-9]*-openroad-checkantennas* 2> /dev/null | sort | tail -n 1)
STEP_FILE=""
if [ -n "$STEP_DIR" ] && [ -f "$STEP_DIR/or_metrics_out.json" ]; then
    STEP_FILE="$STEP_DIR/or_metrics_out.json"
fi
FINAL_FILE="$RUN/final/metrics.json"
if [ ! -f "$FINAL_FILE" ]; then
    FINAL_FILE=""
fi

if [ -z "$FINAL_FILE" ] && [ -z "$STEP_FILE" ]; then
    echo "no antenna data in $RUN: neither final/metrics.json nor an openroad-checkantennas step with or_metrics_out.json" >&2
    exit 2
fi

read_key() {
    # $1 file, $2 key: prints the integer, or nothing when the key is absent
    jq -r --arg k "$2" 'if has($k) then .[$k] else empty end' "$1" 2> /dev/null
}

SRC=""
NETS=""
PINS=""
if [ -n "$FINAL_FILE" ]; then
    NETS=$(read_key "$FINAL_FILE" "$KEY_N")
    PINS=$(read_key "$FINAL_FILE" "$KEY_P")
    if [ -n "$NETS" ] && [ -n "$PINS" ]; then
        SRC=$FINAL_FILE
    fi
fi
SNETS=""
SPINS=""
if [ -n "$STEP_FILE" ]; then
    SNETS=$(read_key "$STEP_FILE" "$KEY_N")
    SPINS=$(read_key "$STEP_FILE" "$KEY_P")
fi
if [ -z "$SRC" ]; then
    NETS=$SNETS
    PINS=$SPINS
    SRC=$STEP_FILE
fi
if [ -z "$SRC" ] || [ -z "$NETS" ] || [ -z "$PINS" ]; then
    echo "no $KEY_N / $KEY_P in ${FINAL_FILE:-final/metrics.json (absent)} or in ${STEP_FILE:-an antenna check step (absent)}" >&2
    exit 2
fi
for v in "$NETS" "$PINS"; do
    case "$v" in
        ''|*[!0-9]*)
            echo "not an integer in $SRC: '$v'" >&2
            exit 2
            ;;
    esac
done

# the two sources must agree
if [ -n "$SNETS" ] && [ -n "$SPINS" ] && { [ "$SNETS" != "$NETS" ] || [ "$SPINS" != "$PINS" ]; }; then
    echo "final/metrics.json ($KEY_N=$NETS, $KEY_P=$PINS) and $STEP_FILE ($KEY_N=$SNETS, $KEY_P=$SPINS) disagree; read the run before trusting either" >&2
    exit 2
fi

# the newest antenna check must come after the last detailed routing, or its numbers describe an earlier layout
DRT_DIR=$(ls -d "$RUN"/[0-9]*-openroad-detailedrouting 2> /dev/null | sort | tail -n 1)
if [ -n "$DRT_DIR" ] && [ -n "$STEP_DIR" ]; then
    drt_n=$(basename "$DRT_DIR" | cut -d- -f1)
    chk_n=$(basename "$STEP_DIR" | cut -d- -f1)
    if [ "$((10#$chk_n))" -lt "$((10#$drt_n))" ]; then
        echo "the newest antenna check ($(basename "$STEP_DIR")) ran before the last detailed routing ($(basename "$DRT_DIR")): its numbers do not describe the routed layout" >&2
        exit 2
    fi
fi

echo "$KEY_N=$NETS"
echo "$KEY_P=$PINS"
echo "source=$SRC"
if [ -n "$STEP_DIR" ]; then
    echo "newest_antenna_check_step=$(basename "$STEP_DIR")"
fi
if [ "$NETS" -eq 0 ] && [ "$PINS" -eq 0 ]; then
    echo "antenna gate: PASS"
    exit 0
fi
echo "antenna gate: FAIL"
exit 1
