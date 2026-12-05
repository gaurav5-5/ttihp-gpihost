#!/usr/bin/env bash
# synth_area.sh: synthesise one module to the IHP SG13 CMOS5L standard cells with yosys and print
# its cell area, cell count, flip-flop count and latch count.
#
# Usage: synth_area.sh [-n NAME] [-o OUTDIR] [-c "CHPARAM ARGS"] [-D NAME[=VALUE]]... <top> <source.v>...
#   -n NAME     base name of the generated NAME.ys and NAME.log (default: the top module name)
#   -o OUTDIR   where NAME.ys and NAME.log are written (default: the current directory)
#   -c ARGS     parameter override, given to yosys as "chparam ARGS <top>", e.g. -c "-set N 24"
#   -D          Verilog define passed to read_verilog
#
# Typical corner liberty, cell area only: no wires, no timing, before placement.
# Environment: PDK_ROOT (the directory of the PDK store) and PDK (default ihp-sg13cmos5l), or PDK_DIR
# (the PDK directory itself); YOSYS (default: yowasp-yosys of the repository venv, else yowasp-yosys or yosys on PATH).
# Exit status: 0 on success; 1 if yosys failed or left unmapped cells; 2 on bad usage, no yosys or no PDK;
#              3 if less than 1500 MB of memory is available.
set -u

ROOT=$(realpath "$(dirname "$(realpath "$0")")/../../../..")
YOSYS=${YOSYS:-}
if [ -z "$YOSYS" ]; then
    if [ -x "$ROOT/.venv/bin/yowasp-yosys" ]; then
        YOSYS=$ROOT/.venv/bin/yowasp-yosys
    else
        YOSYS=$(command -v yowasp-yosys || command -v yosys || true)
    fi
fi
if [ -z "$YOSYS" ]; then
    echo "synth_area.sh: no yosys found (set YOSYS)" >&2
    exit 2
fi
PDK=${PDK:-ihp-sg13cmos5l}
PDK_DIR=${PDK_DIR:-}
if [ -z "$PDK_DIR" ]; then
    if [ -z "${PDK_ROOT:-}" ]; then
        echo "synth_area.sh: set PDK_ROOT to the directory of the PDK store (or PDK_DIR to the PDK directory)" >&2
        exit 2
    fi
    if [ -d "$PDK_ROOT/$PDK/libs.ref" ]; then
        PDK_DIR=$PDK_ROOT/$PDK
    else
        for d in "$PDK_ROOT"/ciel/*/versions/*/"$PDK"; do
            if [ -d "$d/libs.ref" ]; then
                PDK_DIR=$d
            fi
        done
    fi
fi
if [ -z "$PDK_DIR" ]; then
    echo "synth_area.sh: no $PDK directory under $PDK_ROOT" >&2
    exit 2
fi
LIB=${LIB:-$PDK_DIR/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib}
LATCH_MAP=${LATCH_MAP:-$PDK_DIR/libs.tech/librelane/sg13cmos5l_stdcell/latch_map.v}
name=""
outdir="."
chparam=""
defines=""

while getopts "n:o:c:D:" opt; do
    case "$opt" in
        n) name=$OPTARG ;;
        o) outdir=$OPTARG ;;
        c) chparam=$OPTARG ;;
        D) defines="$defines -D$OPTARG" ;;
        *) sed -n '2,16p' "$0" >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

if [ "$#" -lt 2 ]; then
    sed -n '2,16p' "$0" >&2
    exit 2
fi
top=$1
shift
if [ -z "$name" ]; then
    name=$top
fi
if [ ! -r "$LIB" ]; then
    echo "synth_area.sh: liberty file not readable: $LIB" >&2
    exit 2
fi

# the host is shared: do not start under 1500 MB of available memory
avail=$(free -m | awk '/^Mem:/ {print $7}')
if [ "$avail" -lt 1500 ]; then
    echo "synth_area.sh: only $avail MB available, not starting" >&2
    exit 3
fi

mkdir -p "$outdir"
outdir=$(realpath "$outdir")
ys="$outdir/$name.ys"
log="$outdir/$name.log"

# YoWASP yosys runs in a sandbox that replaces /tmp with a private directory,
# so it cannot see host files under /tmp (it reports "Can't open script file").
for p in "$outdir" "$@"; do
    case "$(realpath "$p")" in
        /tmp/*)
            echo "synth_area.sh: $p is under /tmp, which yowasp-yosys cannot read; use a directory under the project" >&2
            exit 2
            ;;
    esac
done

# The generic part is yosys' own "synth -flatten" (the same passes the flow's synthesis is built on),
# so that flip-flops are simple cells before dfflibmap and wide multiplexers, shifts and part selects
# are optimised the way the flow does it. A hand-written pass list used here until 1 Dec 2026 skipped
# those optimisations and overstated a variable part select like flat[idx*W +: W] about tenfold.
# The design is flattened so that the statistics are one block. The PDK latch map turns inferred
# latches into library latches; it changes nothing in a design without latches.
{
    echo "read_liberty -lib $LIB"
    for f in "$@"; do
        echo "read_verilog$defines $(realpath "$f")"
    done
    if [ -n "$chparam" ]; then
        echo "chparam $chparam $top"
    fi
    echo "hierarchy -check -top $top"
    echo "synth -flatten"
    echo "techmap -map $LATCH_MAP"
    echo "dfflibmap -liberty $LIB"
    echo "abc -liberty $LIB"
    echo "opt_clean"
    echo "check"
    echo "stat -liberty $LIB"
} > "$ys"

"$YOSYS" "$ys" > "$log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
    grep -n -E "ERROR|Error" "$log" | head -n 10
    echo "synth_area.sh: yosys failed (exit $rc), see $log"
    exit 1
fi

# numbers come from the last statistics block of the log
area=$(grep -E "Chip area for (top )?module" "$log" | tail -n 1 | awk '{print $NF}')
cells=$(grep -E "^ +Number of cells:" "$log" | tail -n 1 | awk '{print $NF}')
flops=$(awk '/Number of cells:/ {n=0} /sg13cmos5l_(s?df[a-z]*)_[0-9]+ / {n+=$2} END {print n+0}' "$log")
latches=$(awk '/Number of cells:/ {n=0} /sg13cmos5l_dl[a-z]*_[0-9]+ / {n+=$2} END {print n+0}' "$log")
# cells whose name starts with "$" are not library cells; $scopeinfo is flatten's bookkeeping and has no area
unmapped=$(awk '/Number of cells:/ {n=0} /^ +\$/ && $1 != "$scopeinfo" {n+=$2} END {print n+0}' "$log")

echo "top=$top name=$name"
echo "area_um2=$area cells=$cells flops=$flops latches=$latches unmapped=$unmapped"
echo "log=$(realpath "$log")"
echo "note: typical corner, cell area only, before placement; no wires, no timing"

if [ -z "$area" ] || [ "$unmapped" -ne 0 ]; then
    echo "synth_area.sh: no area line or unmapped cells left, the number is not valid"
    exit 1
fi
exit 0
