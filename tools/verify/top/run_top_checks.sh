#!/usr/bin/env bash
# run_top_checks.sh: checks of the GPIHost chip top in src/ (module tt_um_gaurav5_5_gpihost) that the cocotb test in
# test/ does not make:
#   1. Verilator lint (-Wall) of the whole top, as built and with the 2-word FIFO option (FD=2): no warning
#   2. test/smoke.trace and test/smoke_e0.trace are exactly what the toolchain in tools/gpihost writes for the smoke
#      program and for the E0 UART stage (make_smoke_trace.py)
#   3. yosys elaborates the top (hierarchy, proc, flatten) with the hand-placed cells as black boxes
#   4. the elaborated top has 116 hold-delay cells (sg13cmos5l_dlygate4sd3_1) and one SRAM macro instance (check_dly.py)
# Usage: tools/verify/top/run_top_checks.sh        (no arguments; outputs in tools/verify/top/out/)
# Needs on PATH: verilator, python3 (with the packages tools/gpihost needs), yowasp-yosys or yosys.
# Exit 0 only if every check passes.
set -u

# ---- part 1: paths and tools
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
RTL="$ROOT/src"
OUT="$HERE/out"
TOP=tt_um_gaurav5_5_gpihost
for t in verilator python3; do
    if ! command -v "$t" > /dev/null; then
        echo "missing $t: put it on PATH"
        exit 2
    fi
done
YOSYS=""
for t in yowasp-yosys yosys; do
    if [ -z "$YOSYS" ] && command -v "$t" > /dev/null; then
        YOSYS=$t
    fi
done
if [ -z "$YOSYS" ]; then
    echo "missing yowasp-yosys or yosys: put one on PATH"
    exit 2
fi
mapfile -t SRCS < <(sed -n '/^ *source_files:/,/^[^ ]/s/^ *- *"\([^"]*\)".*/\1/p' "$ROOT/info.yaml" | sed "s#^#$RTL/#")
if [ "${#SRCS[@]}" -eq 0 ]; then
    echo "no source_files in $ROOT/info.yaml"
    exit 2
fi
rm -rf "$OUT"
mkdir -p "$OUT"
pass=0
fail=0
result() {
    if [ "$1" -eq 0 ]; then
        echo "PASS  $2"
        pass=$((pass + 1))
    else
        echo "FAIL  $2"
        fail=$((fail + 1))
    fi
}

# ---- part 2: lint
# The delay cell needs a model for Verilator; the one of the cocotb test is used. sram_bb.v gives the SRAM black box.
while IFS='|' read -r name gopt; do
    # shellcheck disable=SC2086
    verilator --lint-only -Wall -Wno-DECLFILENAME --top-module "$TOP" $gopt \
        "${SRCS[@]}" "$ROOT/test/models/sg13cmos5l_dlygate4sd3_1.v" > "$OUT/lint_$name.log" 2>&1
    rc=$?
    nw=$(grep -c "^%" "$OUT/lint_$name.log")
    ok=1
    if [ "$rc" -eq 0 ] && [ "$nw" -eq 0 ]; then
        ok=0
    fi
    result "$ok" "lint $name: exit $rc, $nw warning lines (out/lint_$name.log)"
done <<'EOF'
as_built|
fd2|-GFD=2
n_sram2|-GN_SRAM=2
EOF

# ---- part 3: smoke trace
python3 -I -B "$HERE/make_smoke_trace.py" "$OUT/smoke.trace" > "$OUT/make_smoke_trace.log" 2>&1
rc=$?
ok=1
if [ "$rc" -eq 0 ] && cmp -s "$OUT/smoke.trace" "$ROOT/test/smoke.trace"; then
    ok=0
fi
result "$ok" "test/smoke.trace identical to what make_smoke_trace.py writes (generator exit $rc, out/make_smoke_trace.log)"
ok=1
if [ "$rc" -eq 0 ] && cmp -s "$OUT/smoke_e0.trace" "$ROOT/test/smoke_e0.trace"; then
    ok=0
fi
result "$ok" "test/smoke_e0.trace identical to what make_smoke_trace.py writes (generator exit $rc, out/make_smoke_trace.log)"

# ---- part 4: elaboration and cell counts
# Absolute paths: YoWASP yosys does not resolve paths relative to the current directory (and cannot read /tmp).
"$YOSYS" -q -l "$OUT/yosys_elab.log" -p "read_verilog -DSYNTHESIS $HERE/cells_bb.v ${SRCS[*]}; hierarchy -check -top $TOP; proc; flatten; opt_clean; write_verilog -noattr $OUT/top_flat.v" > /dev/null 2>&1
rc=$?
ok=1
if [ "$rc" -eq 0 ] && [ -s "$OUT/top_flat.v" ]; then
    ok=0
fi
result "$ok" "yosys elaborates $TOP (exit $rc, out/yosys_elab.log)"
if [ "$ok" -eq 0 ]; then
    line=$(python3 -I -B "$HERE/check_dly.py" "$OUT/top_flat.v" --expect 116)
    rc=$?
    result "$rc" "elaborated top: $line"
else
    result 1 "elaborated top: not checked, no netlist"
fi

# ---- part 5: summary
echo "checks: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    exit 1
fi
exit 0
