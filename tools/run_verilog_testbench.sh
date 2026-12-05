#!/usr/bin/env bash
# run_verilog_testbench.sh: compile and run one self-checking Verilog testbench with Icarus Verilog.
#
# Usage: run_verilog_testbench.sh [-g STD] [-D NAME[=VALUE]]... [-I DIR]... [-w FILE.vcd] [-l LOGFILE] <testbench.v> <source.v>...
#   -g STD   language standard passed to iverilog (default 2001; use 2012 for SystemVerilog)
#   -D, -I   passed to iverilog unchanged
#   -w FILE  also write a VCD waveform of every signal to FILE (no change to the testbench needed)
#   -l FILE  save the complete simulation output to FILE (the screen shows only the last lines)
#
# Can be called from any directory: the simulation runs in the directory of the testbench
# (the first file), so a testbench that opens "vectors/x.hex" by relative path finds it.
# The testbench must print a final line "RESULT: PASS ..." or "RESULT: FAIL ...".
# Exit status: 0 only if the run printed "RESULT: PASS" and no "RESULT: FAIL";
#              1 on a failed or missing result line; 2 on a compile error or bad usage.
set -u

IVERILOG=${IVERILOG:-iverilog}
VVP=${VVP:-vvp}
std=2001
args=()
wave=""
logfile=""

while getopts "g:D:I:w:l:" opt; do
    case "$opt" in
        g) std=$OPTARG ;;
        D) args+=("-D$OPTARG") ;;
        I) args+=("-I$(realpath "$OPTARG")") ;;
        w) wave=$OPTARG ;;
        l) logfile=$OPTARG ;;
        *) sed -n '2,14p' "$0" >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

if [ "$#" -lt 1 ]; then
    sed -n '2,14p' "$0" >&2
    exit 2
fi

# make every path absolute before changing directory
sources=()
for f in "$@"; do
    if [ ! -r "$f" ]; then
        echo "run_verilog_testbench.sh: cannot read $f" >&2
        exit 2
    fi
    sources+=("$(realpath "$f")")
done
if [ -n "$wave" ]; then
    mkdir -p "$(dirname "$wave")"
    wave=$(realpath "$wave")
fi
if [ -n "$logfile" ]; then
    mkdir -p "$(dirname "$logfile")"
    logfile=$(realpath "$logfile")
fi

# build products go to a private temporary directory, never next to the sources
work=$(mktemp -d "${TMPDIR:-/tmp}/protemu-sim.XXXXXX")
trap 'rm -rf "$work"' EXIT

# waveform: one extra root module that dumps every signal, so the testbench stays untouched
extra=()
if [ -n "$wave" ]; then
    printf 'module sim_sh_dump;\n  initial begin\n    $dumpfile("%s");\n    $dumpvars;\n  end\nendmodule\n' "$wave" > "$work/dump.v"
    extra=("$work/dump.v")
fi

cd "$(dirname "${sources[0]}")" || exit 2

if ! "$IVERILOG" "-g$std" -Wall "${args[@]}" -o "$work/sim.vvp" "${sources[@]}" "${extra[@]}" > "$work/compile.log" 2>&1; then
    cat "$work/compile.log"
    echo "run_verilog_testbench.sh: COMPILE ERROR"
    exit 2
fi
# warnings are shown, they do not fail the run (the helper dump module's own notice is left out)
grep -i "warning" "$work/compile.log" | grep -v "sim_sh_dump" | head -n 20

"$VVP" "$work/sim.vvp" > "$work/run.log" 2>&1
vvp_rc=$?
tail -n 15 "$work/run.log"
if [ -n "$logfile" ]; then
    cp "$work/run.log" "$logfile"
fi
if [ -n "$wave" ]; then
    echo "run_verilog_testbench.sh: waveform written to $wave"
fi

if grep -q "RESULT: FAIL" "$work/run.log"; then
    echo "run_verilog_testbench.sh: FAIL (testbench reported a failure)"
    exit 1
fi
if ! grep -q "RESULT: PASS" "$work/run.log"; then
    echo "run_verilog_testbench.sh: FAIL (no \"RESULT: PASS\" line; vvp exit status $vvp_rc)"
    exit 1
fi
echo "run_verilog_testbench.sh: PASS"
exit 0
