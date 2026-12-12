#!/usr/bin/env bash
# run_top_checks.sh: checks of the GPIHost chip top in src/ (module tt_um_gaurav5_5_gpihost) that the cocotb test in
# test/ does not make:
#   1. Verilator lint (-Wall) of the whole top, as built and with the 2-word FIFO option (FD=2): no warning
#   2. test/smoke.trace and test/smoke_e0.trace are exactly what the toolchain in tools/gpihost writes for the smoke
#      program and for the E0 UART stage (make_smoke_trace.py), and every test/paths_*.trace is exactly what
#      make_path_traces.py writes (the path tests of the top, expected values from the cycle model), with no
#      other paths_*.trace in test/
#   3. yosys elaborates the top (hierarchy, proc, flatten) with the hand-placed cells as black boxes
#   4. the elaborated top has 116 hold-delay cells (sg13cmos5l_dlygate4sd3_1) and one SRAM macro instance, and the
#      latches of E0 (core), E2, the LUT block and the pin matrix take their data from the delay cells of their own
#      stage and from no other net (check_dly.py)
#   5. test/tb_xinit.v: with the clock stopped and every latch unknown, reset alone keeps all pad drivers off; after
#      every latch and the SRAM are filled with non-zero words, the load of test/smoke.trace through the pins gives a
#      working chip, with the clear sweep after reset (TB_LCLR=1) and without it (TB_LCLR=0); and the test bench
#      fails when one block is left out of the load (its own negative check)
# Usage: tools/verify/top/run_top_checks.sh        (no arguments; outputs in tools/verify/top/out/)
# Needs on PATH: verilator, iverilog, vvp, python3 (with the packages tools/gpihost needs), yowasp-yosys or yosys.
# Exit 0 only if every check passes.
set -u

# ---- part 1: paths and tools
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
RTL="$ROOT/src"
OUT="$HERE/out"
TOP=tt_um_gaurav5_5_gpihost
for t in verilator iverilog vvp python3; do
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

# One path trace per scenario of make_path_traces.py: the committed file must be what the generator writes now.
python3 -I -B "$HERE/make_path_traces.py" "$OUT" > "$OUT/make_path_traces.log" 2>&1
rc=$?
ntrace=0
for gen in "$OUT"/paths_*.trace; do
    if [ -e "$gen" ]; then
        name=$(basename "$gen")
        ntrace=$((ntrace + 1))
        ok=1
        if [ "$rc" -eq 0 ] && cmp -s "$gen" "$ROOT/test/$name"; then
            ok=0
        fi
        result "$ok" "test/$name identical to what make_path_traces.py writes (generator exit $rc, out/make_path_traces.log)"
    fi
done
if [ "$rc" -ne 0 ] || [ "$ntrace" -eq 0 ]; then
    result 1 "make_path_traces.py wrote $ntrace trace file(s), exit $rc (out/make_path_traces.log)"
fi
stale=""
for committed in "$ROOT"/test/paths_*.trace; do
    if [ -e "$committed" ] && [ ! -e "$OUT/$(basename "$committed")" ]; then
        stale="$stale $(basename "$committed")"
    fi
done
ok=0
if [ -n "$stale" ]; then
    ok=1
fi
result "$ok" "no test/paths_*.trace that make_path_traces.py does not write:${stale:- none}"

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
    line=$(python3 -I -B "$HERE/check_dly.py" "$OUT/top_flat.v" --expect 116 \
        --latch-stage 'g_sram_eng[0].u_core.=g_e0' --latch-stage 'u_e2.=g_e2' --latch-stage 'u_bx.=g_bx' \
        --latch-stage 'u_pinmat.=g_pm')
    rc=$?
    result "$rc" "elaborated top: $line"
else
    result 1 "elaborated top: not checked, no netlist"
fi

# ---- part 5: stopped-clock power-on test and overwrite of poisoned latches
# The test bench opens test/smoke.trace relative to the repository root, so vvp runs from there.
while IFS='|' read -r name want defs; do
    # shellcheck disable=SC2086
    iverilog -g2012 -DSIM -DFUNCTIONAL $defs -I"$RTL" -o "$OUT/xinit_$name.vvp" "$ROOT/test/tb_xinit.v" "${SRCS[@]}" \
        "$ROOT"/test/models/RM_IHPSG13_1P_256x32_c2_bm_bist.v "$ROOT"/test/models/RM_IHPSG13_1P_core_behavioral_bm_bist.v \
        "$ROOT"/test/models/sg13cmos5l_dlygate4sd3_1.v > "$OUT/xinit_$name.log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
        (cd "$ROOT" && vvp -n "$OUT/xinit_$name.vvp") >> "$OUT/xinit_$name.log" 2>&1
    fi
    rm -f "$OUT/xinit_$name.vvp"
    line=$(grep "^RESULT:" "$OUT/xinit_$name.log" | tail -1)
    ok=1
    if [ "$rc" -eq 0 ] && [ "${line#RESULT: $want}" != "$line" ]; then
        ok=0
    fi
    result "$ok" "tb_xinit $name: expected $want, got '${line:-no RESULT line}' (compile exit $rc, out/xinit_$name.log)"
done <<'EOF'
lclr1|PASS|-DTB_LCLR=1
lclr0|PASS|-DTB_LCLR=0
lclr0_skip_overwrite|FAIL|-DTB_LCLR=0 -DTB_SKIP_OVERWRITE=1
EOF

# ---- part 6: summary
echo "checks: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    exit 1
fi
exit 0
