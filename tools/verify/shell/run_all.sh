#!/bin/bash
# run_all.sh - regression of the chip shell: host link (gp_host_link), configuration bridge (gp_cfg_bridge, gp_wdr_stage),
# stream FIFOs (gp_stream_fifos, gp_fifo) and pin matrix (gp_pinmat).
#   bash tools/verify/shell/run_all.sh [quick]
# Runs: the base host-link suite (pytest of the Python host model host_model.py, the white-box testbench, 6 co-simulations
# with exact load-clock counts, the sampling-margin sweep), the Icarus testbenches at every parameter value (including
# the FRM_N abandon and glitch tests of the host link), the
# pin-matrix formal proof (sby), verilator --lint-only -Wall per module, the yosys pre-synthesis check that the hardening
# flow runs (read_verilog, hierarchy, proc, check), and the mutation check (run_mutants.sh).
# "quick" skips the margin sweep and the mutants. Design sources are read from src/ of the repository.
# Needs on PATH: iverilog, vvp, verilator, python3 with pytest, yosys or yowasp-yosys, sby or yowasp-sby (with the
# matching smtbmc and witness tools and z3). Needs PDK_ROOT and PDK (ihp-sg13cmos5l) for the standard-cell models.
# Outputs: out/ beside this script. Exit status 0 only if every item passed.
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
D=$ROOT/src
TB=$HERE
OUT=$HERE/out
LOG=$OUT/logs
W=$OUT/work
SIM=$ROOT/tools/run_verilog_testbench.sh
QUICK=${1:-}

for t in iverilog vvp verilator python3; do
    if ! command -v "$t" > /dev/null; then echo "run_all.sh: $t not found on PATH"; exit 2; fi
done
if ! python3 -c "import pytest" 2> /dev/null; then echo "run_all.sh: python3 has no pytest (put a venv with pytest first on PATH)"; exit 2; fi
if command -v yowasp-yosys > /dev/null; then YOSYS=yowasp-yosys; elif command -v yosys > /dev/null; then YOSYS=yosys; else
    echo "run_all.sh: neither yowasp-yosys nor yosys on PATH"; exit 2; fi
if command -v yowasp-sby > /dev/null; then
    SBYCMD="yowasp-sby --yosys yowasp-yosys --smtbmc yowasp-yosys-smtbmc --witness yowasp-yosys-witness"
elif command -v sby > /dev/null; then SBYCMD="sby"; else
    echo "run_all.sh: neither yowasp-sby nor sby on PATH"; exit 2; fi
if [ -z "${PDK_ROOT:-}" ] || [ -z "${PDK:-}" ]; then echo "run_all.sh: set PDK_ROOT and PDK (PDK=ihp-sg13cmos5l)"; exit 2; fi
PDK_DIR=$PDK_ROOT/$PDK
if [ ! -d "$PDK_DIR/libs.ref" ]; then
    PDK_DIR=$(ls -d "$PDK_ROOT"/ciel/*/versions/*/"$PDK" 2> /dev/null | head -n 1)
fi
CELLV=$PDK_DIR/libs.ref/sg13cmos5l_stdcell/verilog
LIB=$PDK_DIR/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib
if [ ! -f "$CELLV/sg13cmos5l_stdcell.v" ] || [ ! -f "$LIB" ]; then
    echo "run_all.sh: sg13cmos5l_stdcell not found under PDK_ROOT=$PDK_ROOT PDK=$PDK"; exit 2; fi
for f in gp_host_link gp_cfg_bridge gp_wdr_stage gp_stream_fifos gp_fifo gp_pinmat ce_wcfg ce_lgate ce_lword ce_wreg; do
    if [ ! -f "$D/$f.v" ]; then echo "run_all.sh: $D/$f.v missing"; exit 2; fi
done
export IVERILOG
IVERILOG=$(command -v iverilog)
export VVP
VVP=$(command -v vvp)

rm -rf "$W"
mkdir -p "$LOG" "$W"
avail=$(free -m | awk '/^Mem:/ {print $7}')
if [ "$avail" -lt 1500 ]; then
    echo "run_all.sh: only $avail MB available, not starting"
    exit 3
fi

npass=0
nfail=0
table=""
record() {   # record <item> <rc> <detail>
    if [ "$2" -eq 0 ]; then
        npass=$((npass + 1)); table="$table| $1 | PASS | $3 |"$'\n'
        echo "PASS  $1"
    else
        nfail=$((nfail + 1)); table="$table| $1 | **FAIL** | $3 |"$'\n'
        echo "FAIL  $1: $3"
    fi
}
run_sim() {  # run_sim <item> <run_verilog_testbench.sh args...>; full output in out/logs/<item>.log, run_verilog_testbench.sh summary in out/logs/<item>.sim
    local item=$1
    shift
    local f
    f=$(echo "$item" | tr ' =' '__')
    rm -f "$LOG/$f.log"
    "$SIM" -l "$LOG/$f.log" "$@" > "$LOG/$f.sim" 2>&1
    local rc=$?
    local last
    last=$(grep -h -E "RESULT:" "$LOG/$f.log" 2>/dev/null | tail -n 1)
    if [ -z "$last" ]; then last="$(grep -h -E "run_verilog_testbench.sh|rror" "$LOG/$f.sim" | head -n 2 | tr '\n' ' ') (out/logs/$f.sim)"; fi
    record "$item" "$rc" "$last"
}

CE="$D/ce_wcfg.v $D/ce_lgate.v $D/ce_lword.v $D/ce_wreg.v"
DLY=$TB/sg13cmos5l_dlygate4sd3_1.v

# ---------------------------------------------------------------- 1. base host-link suite against gp_host_link
echo "== base host-link suite against gp_host_link"
(cd "$TB" && PYTHONDONTWRITEBYTECODE=1 python3 -m pytest -q -p no:cacheprovider test_host_model.py) > "$LOG/base_pytest.log" 2>&1
rc=$?
record "Python model check: pytest test_host_model.py (host_model.py only, no RTL)" "$rc" "$(tail -n 1 "$LOG/base_pytest.log")"

"$IVERILOG" -g2001 -o "$W/base.vvp" "$TB/tb_host_link.v" "$TB/host_link_o8_wrap.v" "$D/gp_host_link.v" \
    > "$LOG/base_tb.log" 2>&1 && timeout 300 "$VVP" "$W/base.vvp" >> "$LOG/base_tb.log" 2>&1
npc=$(grep -c "^\[PASS\]" "$LOG/base_tb.log")
nfc=$(grep -c "^\[FAIL\]" "$LOG/base_tb.log")
res=$(grep "RESULT:" "$LOG/base_tb.log" | tail -n 1)
rc=1
if [ "$res" = "RESULT: 0 errors" ] && [ "$nfc" -eq 0 ] && [ "$npc" -eq 41 ]; then rc=0; fi
record "base tb_host_link.v (10 groups)" "$rc" "$res; [PASS] $npc of 41, [FAIL] $nfc"

mkdir -p "$W/traces"
(cd "$TB" && python3 -B host_model.py "$W/traces") > /dev/null 2>&1
"$IVERILOG" -g2001 -o "$W/cosim.vvp" "$TB/tb_host_link_cosim.v" "$TB/host_link_o8_wrap.v" "$D/gp_host_link.v" \
    > "$LOG/base_cosim.log" 2>&1
declare -A MEAS=([load16k_n1]=16454 [load16k_n4]=65808 [load16k_n16]=263216 [load64k_n1]=65606 [load64k_n4]=262416 [load64k_n16]=1049648)
while read -r name n len; do
    read -r cn clen tload t1 first < "$W/traces/$name.cfg"
    out=$("$VVP" "$W/cosim.vvp" +TRACE="$W/traces/$name.trace" +MEM="$W/traces/$name.mem" +N="$n" +TLOAD="$tload" 2>&1)
    echo "$out" >> "$LOG/base_cosim.log"
    res=$(echo "$out" | grep "RESULT:")
    clocks=$(echo "$out" | grep LOADCLOCKS | awk '{print $2}')
    rc=1
    case "$res" in *PASS*) if [ "$clocks" = "${MEAS[$name]}" ]; then rc=0; fi ;; esac
    record "base co-simulation $name" "$rc" "$res; load clocks $clocks (expected ${MEAS[$name]})"
done < "$W/traces/cases.txt"

if [ "$QUICK" != "quick" ]; then
    declare -A MARGIN=([1]=" 0" [2]=" 0 1" [3]=" -1 0 1" [4]=" -1 0 1 2" [8]=" -3 -2 -1 0 1 2 3 4"
                       [16]="$(for s in $(seq -7 8); do printf ' %d' "$s"; done)"
                       [32]="$(for s in $(seq -15 16); do printf ' %d' "$s"; done)"
                       [5]="")
    : > "$LOG/base_margin.log"
    while read -r name n len; do
        read -r cn clen tload t1 first < "$W/traces/$name.cfg"
        ok=""
        for s in $(seq -$((n + 4)) $((n + 4))); do
            res=$("$VVP" "$W/cosim.vvp" +TRACE="$W/traces/$name.trace" +MEM="$W/traces/$name.mem" +N="$n" +TLOAD="$tload" +SKEW="$s" 2>&1 | grep "RESULT:")
            case "$res" in *PASS*) ok="$ok $s" ;; esac
        done
        echo "N=$n passing skews:$ok" >> "$LOG/base_margin.log"
        if [ -n "${MARGIN[$n]+x}" ] && [ "$n" != "5" ]; then
            rc=1
            if [ "$ok" = "${MARGIN[$n]}" ]; then rc=0; fi
            record "base margin sweep N=$n" "$rc" "passing skews:$ok (expected:${MARGIN[$n]})"
        fi
    done < "$W/traces/margin_cases.txt"
fi

# ---------------------------------------------------------------- 2. shell testbenches
echo "== shell testbenches"
for m in 0 1; do
    run_sim "tb_wdr_stage WDR_MODE=$m clock stopped in reset" -D WDR_MODE=$m "$TB/tb_wdr_stage.v" "$D/gp_wdr_stage.v" "$DLY" $CE
    run_sim "tb_wdr_stage WDR_MODE=$m clock running in reset" -D WDR_MODE=$m -D CLKRUN "$TB/tb_wdr_stage.v" "$D/gp_wdr_stage.v" "$DLY" $CE
done
run_sim "tb_wdr_stage WDR_MODE=1 with the PDK cell model" -D WDR_MODE=1 "$TB/tb_wdr_stage.v" "$D/gp_wdr_stage.v" $CE \
    "$CELLV/sg13cmos5l_stdcell.v" "$CELLV/sg13cmos5l_udp.v"
for m in 0 1; do
    run_sim "tb_cfg_bridge WDR_MODE=$m clock stopped in reset" -D WDR_MODE=$m "$TB/tb_cfg_bridge.v" "$D/gp_cfg_bridge.v" "$D/gp_wdr_stage.v" "$DLY" $CE
    run_sim "tb_cfg_bridge WDR_MODE=$m clock running in reset" -D WDR_MODE=$m -D CLKRUN "$TB/tb_cfg_bridge.v" "$D/gp_cfg_bridge.v" "$D/gp_wdr_stage.v" "$DLY" $CE
done
run_sim "tb_host_readback" "$TB/tb_host_readback.v" "$D/gp_host_link.v" "$D/gp_cfg_bridge.v" "$D/gp_wdr_stage.v" \
    "$D/gp_stream_fifos.v" "$D/gp_fifo.v" "$DLY" $CE
run_sim "tb_host_race" "$TB/tb_host_race.v" "$D/gp_host_link.v" "$D/gp_cfg_bridge.v" \
    "$D/gp_wdr_stage.v" "$D/gp_stream_fifos.v" "$D/gp_fifo.v" "$DLY" $CE
for m in 1 0; do
    for f in 1 0; do
        run_sim "tb_shell_pm WDR_MODE=$m FAST_PAD=$f" -D WDR_MODE=$m -D FAST_PAD=$f "$TB/tb_shell_pm.v" "$D/gp_cfg_bridge.v" \
            "$D/gp_pinmat.v" "$D/gp_wdr_stage.v" "$DLY" $CE
    done
done
for f in 1 0; do
    run_sim "tb_pinmat FAST_PAD=$f" -D FAST_PAD=$f "$TB/tb_pinmat.v" "$D/gp_pinmat.v" "$D/gp_wdr_stage.v" "$DLY" $CE
done
for fd in 4 2; do
    run_sim "tb_stream_fifos FD=$fd" -D FD=$fd "$TB/tb_stream_fifos.v" "$D/gp_stream_fifos.v" "$D/gp_fifo.v" $CE
done
# abandoned frames: every abandon position and phase at N = 4, 1, 2, 3 and a thinned sweep up to N = 255
run_sim "tb_host_abandon" "$TB/tb_host_abandon.v" "$D/gp_host_link.v"
# FRM_N glitches inside a frame, orphan frames, the hold-off before a frame start, the FRM_N rise margin at the end of a frame
run_sim "tb_host_glitch" "$TB/tb_host_glitch.v" "$D/gp_host_link.v"

# ---------------------------------------------------------------- 3. formal (pin matrix: open drain never drives high)
echo "== formal (sby)"
(cd "$TB" && timeout 3600 $SBYCMD -j 1 --prefix "$W/pinmat_od" -f pinmat_od.sby) > "$LOG/sby.log" 2>&1
for t in prove_fast prove_slow cover_fast; do
    st=$(cat "$W/pinmat_od_$t/status" 2>/dev/null)
    cp "$W/pinmat_od_$t/logfile.txt" "$LOG/sby_$t.log" 2>/dev/null
    how=$(grep -E "summary: (successful|failed|Elapsed)|Status: |reached cover|Unreached" "$LOG/sby_$t.log" 2>/dev/null | grep -v Elapsed | tail -n 3 | sed 's/^.*summary: //' | tr '\n' ';')
    rc=1
    case "$st" in PASS*) rc=0 ;; esac
    record "formal pinmat_od $t" "$rc" "${st:-no status}; $how"
done

# ---------------------------------------------------------------- 4. lint
echo "== verilator --lint-only -Wall"
lint() {     # lint <item> <verilator args...>
    local item=$1
    shift
    verilator --lint-only -Wall "$@" > "$LOG/lint_$item.log" 2>&1
    local rc=$?
    local nw
    nw=$(grep -c "^%Warning" "$LOG/lint_$item.log")
    local ne
    ne=$(grep -c "^%Error" "$LOG/lint_$item.log")
    if [ "$nw" -ne 0 ]; then rc=1; fi
    record "lint $item" "$rc" "$nw warnings, $ne errors"
}
lint gp_host_link --top-module gp_host_link "$D/gp_host_link.v"
for m in 0 1; do
    lint "gp_wdr_stage_m$m" --top-module gp_wdr_stage -GWDR_MODE=$m "$D/gp_wdr_stage.v" "$DLY"
    lint "gp_cfg_bridge_m$m" --top-module gp_cfg_bridge -GWDR_MODE=$m "$D/gp_cfg_bridge.v" "$D/gp_wdr_stage.v" "$DLY"
done
for fd in 4 2; do
    lint "gp_fifo_fd$fd" --top-module gp_fifo -GFD=$fd "$D/gp_fifo.v" "$D/ce_lgate.v" "$D/ce_lword.v"
    lint "gp_stream_fifos_fd$fd" --top-module gp_stream_fifos -GFD=$fd "$D/gp_stream_fifos.v" "$D/gp_fifo.v" "$D/ce_lgate.v" "$D/ce_lword.v"
done
for f in 1 0; do
    lint "gp_pinmat_fast$f" --top-module gp_pinmat -GFAST_PAD=$f "$D/gp_pinmat.v" $CE
done

# ---------------------------------------------------------------- 5. the hardening flow's pre-synthesis check
# The flow runs read_verilog -DSYNTHESIS, hierarchy -check, proc, check and stops when check reports any problem.
# One run per shell top, default parameters, standard-cell library read as black boxes.
echo "== yosys pre-synthesis check"
SH="$D/gp_host_link.v $D/gp_cfg_bridge.v $D/gp_wdr_stage.v $D/gp_stream_fifos.v $D/gp_fifo.v $D/gp_pinmat.v $CE"
for top in gp_host_link gp_cfg_bridge gp_stream_fifos gp_pinmat; do
    {
        echo "read_liberty -lib $LIB"
        for f in $SH; do echo "read_verilog -DSYNTHESIS $f"; done
        echo "hierarchy -check -top $top"
        echo "proc"
        echo "check"
    } > "$W/presynth_$top.ys"
    "$YOSYS" -q -l "$LOG/presynth_$top.log" "$W/presynth_$top.ys" > /dev/null 2>&1
    rc=$?
    n=$(grep -o "Found and reported [0-9]* problems" "$LOG/presynth_$top.log" | grep -o "[0-9]*")
    if [ "$rc" -eq 0 ] && [ "${n:-x}" != "0" ]; then rc=1; fi
    record "yosys pre-synthesis check $top" "$rc" "problems=${n:-none reported (yosys exit $rc)}"
done

# ---------------------------------------------------------------- 6. mutants
if [ "$QUICK" != "quick" ]; then
    echo "== mutants (about 69 min)"
    bash "$TB/run_mutants.sh" > "$LOG/mutants.log" 2>&1
    rc=$?
    record "mutation check (run_mutants.sh)" "$rc" "$(tail -n 1 "$LOG/mutants.log")"
fi

rm -rf "$W"
echo
echo "| Item | Result | Detail |"
echo "|---|---|---|"
printf '%s' "$table"
echo
echo "run_all.sh: $npass passed, $nfail failed"
if [ "$nfail" -ne 0 ]; then exit 1; fi
exit 0
