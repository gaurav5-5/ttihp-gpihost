#!/usr/bin/env bash
# run_suite.sh: run every Verilog testbench of a directory and print one results table.
#
# Usage: run_suite.sh [-g STD] [-w WAVEDIR] [-L LISTFILE] <directory>
#   -g STD       language standard passed to iverilog (default 2001)
#   -w WAVEDIR   also write one VCD waveform per test into WAVEDIR
#   -L LISTFILE  test list kept outside <directory> (for a directory you must not write to)
#
# Which sources belong to which testbench:
#   1. A test list (-L LISTFILE, else <directory>/tests.list): each non-comment line is
#      "name: tb.v source.v ...", file names relative to <directory>.
#   2. Otherwise tb_NAME.v is paired with NAME.v from the same directory.
#      A testbench with no matching NAME.v is reported as SKIPPED.
#
# Output: a Markdown table (test, result, seconds, last result line), then for each
# failed test the lines of its output that contain FAIL or ERROR.
# Exit status: 0 if every test passed, 1 if any failed, 3 if none failed but some were skipped,
#              2 on bad usage.
set -u

HERE=$(dirname "$(realpath "$0")")
std=2001
wavedir=""
listfile=""

while getopts "g:w:L:" opt; do
    case "$opt" in
        g) std=$OPTARG ;;
        w) wavedir=$OPTARG ;;
        L) listfile=$OPTARG ;;
        *) sed -n '2,19p' "$0" >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
    sed -n '2,19p' "$0" >&2
    exit 2
fi
dir=$(realpath "$1")
if [ -z "$listfile" ] && [ -r "$dir/tests.list" ]; then
    listfile="$dir/tests.list"
fi
if [ -n "$listfile" ] && [ ! -r "$listfile" ]; then
    echo "run_suite.sh: cannot read test list $listfile" >&2
    exit 2
fi
if [ -n "$wavedir" ]; then
    mkdir -p "$wavedir"
    wavedir=$(realpath "$wavedir")
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/protemu-suite.XXXXXX")
trap 'rm -rf "$work"' EXIT

# build the list of tests as lines "name|file file ..."
if [ -n "$listfile" ]; then
    grep -v -E '^\s*(#|$)' "$listfile" | sed -E 's/^\s*([^:]+)\s*:\s*/\1|/' > "$work/tests"
else
    for tb in "$dir"/tb_*.v; do
        if [ ! -e "$tb" ]; then
            continue
        fi
        name=$(basename "$tb" .v)
        name=${name#tb_}
        if [ -e "$dir/$name.v" ]; then
            echo "$name|tb_$name.v $name.v"
        else
            echo "$name|SKIP"
        fi
    done > "$work/tests"
fi
if [ ! -s "$work/tests" ]; then
    echo "run_suite.sh: no tests found in $dir (no tests.list and no tb_*.v)" >&2
    exit 2
fi

passed=0
failed=0
skipped=0
echo "| Test | Result | Seconds | Last result line |"
echo "|---|---|---|---|"
while IFS='|' read -r name files; do
    if [ "$files" = "SKIP" ]; then
        skipped=$((skipped + 1))
        echo "| $name | SKIPPED | | no $name.v beside tb_$name.v; name its sources in a test list (-L) |"
        continue
    fi
    args=(-g "$std" -l "$work/$name.log")
    if [ -n "$wavedir" ]; then
        args+=(-w "$wavedir/$name.vcd")
    fi
    t0=$(date +%s.%N)
    # word splitting of $files is intended: it is the list of source files
    # shellcheck disable=SC2086
    (cd "$dir" && "$HERE/sim.sh" "${args[@]}" $files) > "$work/$name.out" 2>&1
    rc=$?
    t1=$(date +%s.%N)
    secs=$(awk -v a="$t0" -v b="$t1" 'BEGIN {printf "%.1f", b - a}')
    last=$(grep "RESULT:" "$work/$name.log" 2>/dev/null | tail -n 1)
    if [ "$rc" -eq 0 ]; then
        passed=$((passed + 1))
        echo "| $name | PASS | $secs | $last |"
    elif [ "$rc" -eq 2 ]; then
        failed=$((failed + 1))
        echo "$name" >> "$work/failed"
        echo "| $name | COMPILE ERROR | $secs | |"
    else
        failed=$((failed + 1))
        echo "$name" >> "$work/failed"
        echo "| $name | **FAIL** | $secs | ${last:-no RESULT line} |"
    fi
done < "$work/tests"

echo
echo "$passed passed, $failed failed, $skipped skipped (directory: $dir)"

if [ -e "$work/failed" ]; then
    while read -r name; do
        echo
        echo "--- $name: lines with FAIL or ERROR ---"
        if [ -s "$work/$name.log" ]; then
            grep -n -E "FAIL|ERROR|error" "$work/$name.log" | head -n 12
        else
            head -n 12 "$work/$name.out"
        fi
    done < "$work/failed"
fi
if [ -n "$wavedir" ]; then
    echo
    echo "waveforms: $wavedir/<test>.vcd"
fi

if [ "$failed" -ne 0 ]; then
    exit 1
fi
if [ "$skipped" -ne 0 ]; then
    exit 3
fi
exit 0
