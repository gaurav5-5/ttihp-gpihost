#!/usr/bin/env bash
# run_blocks.sh: verification suite of the engine and LUT-fabric blocks in src/ (see README.md).
# Usage: tools/verify/blocks/run_blocks.sh            (no arguments; the repository root is found from this file's location)
# Needs on PATH: iverilog, vvp, verilator, python3, and yowasp-yosys or yosys. Needs PDK_ROOT and PDK (the SRAM macro model).
# Prints one line per check and a final count; exit status 0 only if every check passed. All output goes to out/ here.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
RTL="$ROOT/src"
TB="$HERE/tb"
REFD="$HERE/ref"
GEN="$HERE/gen/gen_bx_block.py"
ARCHD="$ROOT/tools/gpihost/arch"
OUT="$HERE/out"

# ---- tools and PDK (stop with one line naming what is missing)
for t in iverilog vvp verilator python3; do
    if ! command -v "$t" > /dev/null 2>&1; then
        echo "run_blocks.sh: '$t' not found on PATH"
        exit 2
    fi
done
if ! command -v yowasp-yosys > /dev/null 2>&1 && ! command -v yosys > /dev/null 2>&1; then
    echo "run_blocks.sh: neither 'yowasp-yosys' nor 'yosys' found on PATH"
    exit 2
fi
if [ -z "${PDK_ROOT:-}" ] || [ -z "${PDK:-}" ]; then
    echo "run_blocks.sh: set PDK_ROOT and PDK (for example PDK=ihp-sg13cmos5l) to find the SRAM macro model"
    exit 2
fi
SRAMV=""
if [ -d "$PDK_ROOT/$PDK/libs.ref/sg13cmos5l_sram/verilog" ]; then
    SRAMV="$PDK_ROOT/$PDK/libs.ref/sg13cmos5l_sram/verilog"
else
    for d in "$PDK_ROOT"/ciel/*/versions/*/"$PDK"/libs.ref/sg13cmos5l_sram/verilog; do
        if [ -d "$d" ]; then
            SRAMV="$d"
        fi
    done
fi
if [ -z "$SRAMV" ] || [ ! -f "$SRAMV/RM_IHPSG13_1P_256x32_c2_bm_bist.v" ]; then
    echo "run_blocks.sh: no libs.ref/sg13cmos5l_sram/verilog/RM_IHPSG13_1P_256x32_c2_bm_bist.v under PDK_ROOT=$PDK_ROOT PDK=$PDK"
    exit 2
fi
SRAM="$SRAMV/RM_IHPSG13_1P_256x32_c2_bm_bist.v $SRAMV/RM_IHPSG13_1P_core_behavioral_bm_bist.v"
PY="python3 -I -B"

rm -rf "$OUT"
mkdir -p "$OUT/gen" "$OUT/log"

CELLS="$RTL/ce_wcfg.v $RTL/ce_lgate.v $RTL/ce_lword.v $RTL/ce_wreg.v"
CORE="$RTL/ce_core.v $RTL/ce_slotlat.v $CELLS $RTL/ce_lutcell.v $RTL/lfsr_unit.v $RTL/runlen_unit.v $RTL/match_row.v"
REF="$REFD/ce_core_ref.v $REFD/ce_slotmem.v"
BXC="$RTL/bx_cell.v $RTL/bx_wreg.v $CELLS"
WDR="$RTL/gp_wdr_stage.v $TB/sg13cmos5l_dlygate4sd3_1.v"
SRAMENG="$RTL/ce_core.v $RTL/ce_slotsram.v $RTL/ce_sramarb.v $CELLS $RTL/ce_lutcell.v $RTL/lfsr_unit.v $RTL/runlen_unit.v $RTL/match_row.v $WDR $SRAM"
LOCK="$TB/tb_lock.v $TB/lk_eng.v $REFD/ce_core_ref.v $SRAMENG"
TWOENG="$RTL/gp_cfg_bridge.v $SRAMENG"
K16="$RTL/bx_block.v"
K8="$OUT/gen/N16_K8/bx_block.v"

npass=0
nfail=0
report() {   # report <PASS|FAIL> <check name> <detail>
    printf '%-4s  %-58s %s\n' "$1" "$2" "$3"
    if [ "$1" = PASS ]; then
        npass=$((npass + 1))
    else
        nfail=$((nfail + 1))
    fi
}

# ---- 1. LUT-fabric generator: src/bx_block.v and the published routing tables are what the generator writes now
gen_block() {   # gen_block <name> <generator arguments...>
    name=$1
    shift
    if $PY "$GEN" "$@" --out "$OUT/gen/$name" > "$OUT/log/gen_$name.log" 2>&1; then
        return 0
    fi
    return 1
}
if gen_block N16_K16 --cells 16 --levels 4 --lanes 16 --sw 4 --store 1 --lclr 1; then
    if cmp -s "$OUT/gen/N16_K16/bx_block.v" "$K16"; then
        report PASS "generate N16 K16: equals src/bx_block.v" "identical"
    else
        report FAIL "generate N16 K16: equals src/bx_block.v" "generator output differs from src/bx_block.v"
    fi
    if [ -f "$ARCHD/N16_K16.json" ]; then
        if cmp -s "$OUT/gen/N16_K16/arch.json" "$ARCHD/N16_K16.json"; then
            report PASS "generate N16 K16: equals tools/gpihost/arch/N16_K16.json" "identical"
        else
            report FAIL "generate N16 K16: equals tools/gpihost/arch/N16_K16.json" "routing table differs"
        fi
    fi
else
    report FAIL "generate N16 K16" "$(tail -n 1 "$OUT/log/gen_N16_K16.log")"
fi
if gen_block N16_K8 --cells 16 --levels 4 --lanes 8 --sw 4 --lanedup 4 --store 1 --lclr 1; then
    if [ -f "$ARCHD/N16_K8.json" ]; then
        if cmp -s "$OUT/gen/N16_K8/arch.json" "$ARCHD/N16_K8.json"; then
            report PASS "generate N16 K8: equals tools/gpihost/arch/N16_K8.json" "identical"
        else
            report FAIL "generate N16 K8: equals tools/gpihost/arch/N16_K8.json" "routing table differs"
        fi
    else
        report PASS "generate N16 K8" "generated (no published table to compare)"
    fi
else
    report FAIL "generate N16 K8" "$(tail -n 1 "$OUT/log/gen_N16_K8.log")"
fi
if gen_block N24_K16 --cells 24 --levels 4 --lanes 16 --sw 4 --store 1 --lclr 1; then
    report PASS "generate N24 K16" "generated, architecture check passed"
else
    report FAIL "generate N24 K16" "$(tail -n 1 "$OUT/log/gen_N24_K16.log")"
fi
if gen_block N24_D3_K16 --cells 24 --levels 3 --lanes 16 --sw 4 --store 1 --lclr 1; then
    report PASS "generate N24 D3 K16" "generated, architecture check passed"
else
    report FAIL "generate N24 D3 K16" "$(tail -n 1 "$OUT/log/gen_N24_D3_K16.log")"
fi

# ---- 2. structural: every latch word reads the shell's staged write data
if $PY "$TB/check_wdr_net.py" --rtl "$RTL" --work "$OUT/wdrchk" --bx "K16=$K16" --bx "K8=$K8" > "$OUT/log/check_wdr_net.log" 2>&1; then
    report PASS "check_wdr_net (every ce_lword.d is wdr_in)" "$(grep '^RESULT:' "$OUT/log/check_wdr_net.log")"
else
    report FAIL "check_wdr_net (every ce_lword.d is wdr_in)" "$(grep -m 1 '^FAIL' "$OUT/log/check_wdr_net.log") $(grep '^RESULT:' "$OUT/log/check_wdr_net.log")"
fi

# ---- 3. simulations: each test bench ends with "RESULT: PASS (0 errors)" or "RESULT: FAIL (n errors)"
nsim=0
sim_check() {   # sim_check <name> [-g STD] [-D ...]... <sources...>
    name=$1
    shift
    std=2001
    if [ "$1" = "-g" ]; then
        std=$2
        shift 2
    fi
    nsim=$((nsim + 1))
    log="$OUT/log/sim_$nsim.log"
    exe="$OUT/log/sim_$nsim.vvp"
    if ! iverilog "-g$std" -Wall -o "$exe" "$@" > "$log" 2>&1; then
        report FAIL "$name" "compile error: $(grep -m 1 -i error "$log")"
        return
    fi
    vvp -n "$exe" >> "$log" 2>&1
    rm -f "$exe"
    if grep -q '^RESULT: PASS' "$log" && ! grep -q 'RESULT: FAIL' "$log"; then
        report PASS "$name" "$(grep '^RESULT:' "$log" | tail -n 1)"
    else
        report FAIL "$name" "$(grep -m 1 '^FAIL' "$log") $(grep 'RESULT:' "$log" | tail -n 1) (log: out/log/sim_$nsim.log)"
    fi
}
sim_check "tb_lfsr_unit (16-bit LFSR, widths 0..16, catalogue CRCs)"  "$TB/tb_lfsr_unit.v" "$RTL/lfsr_unit.v"
sim_check "tb_slotlat_shell"                                  "$TB/tb_slotlat_shell.v" $REF $CORE
sim_check "tb_slotlat_shell FLOP_MV=1"                        -D TB_FLOP_MV=1 "$TB/tb_slotlat_shell.v" $REF $CORE
sim_check "tb_slotlat_shell WDR_POS"                          -D TB_WDR_POS=1 "$TB/tb_slotlat_shell.v" $REF $CORE
sim_check "tb_slotlat_shell FLOP_MV=1 WDR_POS"                -D TB_FLOP_MV=1 -D TB_WDR_POS=1 "$TB/tb_slotlat_shell.v" $REF $CORE
sim_check "tb_slotlat_shell on ce_eng_lat"                    -D TB_WRAP=1 "$TB/tb_slotlat_shell.v" "$RTL/ce_eng_lat.v" $REF $CORE
sim_check "tb_slotlat_shell on ce_eng_lat, FLOP_MV=1 WDR_POS" -D TB_WRAP=1 -D TB_FLOP_MV=1 -D TB_WDR_POS=1 "$TB/tb_slotlat_shell.v" "$RTL/ce_eng_lat.v" $REF $CORE
sim_check "tb_e2_rand (32 slots, 16 rows, soft reset) seed 2" -D SEED=2 -D NPH=40 "$TB/tb_e2_rand.v" "$RTL/ce_eng_lat.v" $REF $CORE $WDR
sim_check "tb_e2_rand seed 3, FLOP_MV=1 WDR_POS"              -D SEED=3 -D NPH=40 -D TB_FLOP_MV=1 -D TB_WDR_POS=1 "$TB/tb_e2_rand.v" "$RTL/ce_eng_lat.v" $REF $CORE $WDR
sim_check "tb_can_destuff (CAN runlen reset on clear action)" "$TB/tb_can_destuff.v" "$RTL/ce_eng_lat.v" $CORE
sim_check "tb_lock (SRAM engine) seed 1"                      -g 2012 -D SIM -D FUNCTIONAL -D SEED=1 $LOCK
sim_check "tb_lock (SRAM engine) seed 3"                      -g 2012 -D SIM -D FUNCTIONAL -D SEED=3 $LOCK
sim_check "tb_lock (SRAM engine) seed 7"                      -g 2012 -D SIM -D FUNCTIONAL -D SEED=7 $LOCK
sim_check "tb_lock seed 4, FLOP_MV=1 WDR_POS"                 -g 2012 -D SIM -D FUNCTIONAL -D SEED=4 -D TB_WDR_POS=1 -D TB_FLOP_MV=1 $LOCK
sim_check "tb_lock with table lookup (A6), seed 2"            -g 2012 -D SIM -D FUNCTIONAL -D SEED=2 -D TB_A6=1 $LOCK
sim_check "tb_lock with table lookup (A6), seed 6"            -g 2012 -D SIM -D FUNCTIONAL -D SEED=6 -D TB_A6=1 $LOCK
sim_check "tb_lock soft reset while running (T5), seed 2"     -g 2012 -D SIM -D FUNCTIONAL -D SEED=2 -D TB_SRST=1 $LOCK
sim_check "tb_lock soft reset while running (T5), seed 7"     -g 2012 -D SIM -D FUNCTIONAL -D SEED=7 -D TB_SRST=1 $LOCK
sim_check "tb_lock T5 TB_CPLAIN (reset values)"               -g 2012 -D SIM -D FUNCTIONAL -D SEED=2 -D TB_SRST=1 -D TB_CPLAIN=1 $LOCK
sim_check "tb_lock T5 with A6, FLOP_MV=1 WDR_POS, seed 4"     -g 2012 -D SIM -D FUNCTIONAL -D SEED=4 -D TB_SRST=1 -D TB_A6=1 -D TB_WDR_POS=1 -D TB_FLOP_MV=1 $LOCK
sim_check "tb_a6_srst_race (2 SRAM engines + bridge)"         -g 2012 -D SIM -D FUNCTIONAL "$TB/tb_a6_srst_race.v" $TWOENG
sim_check "tb_race_sweep, restart sequence (40 timings)"      -g 2012 -D SIM -D FUNCTIONAL -D MODE=0 "$TB/tb_race_sweep.v" $TWOENG
sim_check "tb_race_sweep, stop then soft reset (40 timings)"  -g 2012 -D SIM -D FUNCTIONAL -D MODE=1 "$TB/tb_race_sweep.v" $TWOENG
sim_check "tb_bx_latch  N16 K16"                              "$TB/tb_bx_latch.v"  "$K16" $BXC
sim_check "tb_bx_latch  N16 K8"                               "$TB/tb_bx_latch.v"  "$K8" $BXC
sim_check "tb_bx_latch2 N16 K16"                              "$TB/tb_bx_latch2.v" "$K16" $BXC
sim_check "tb_bx_latch2 N16 K8"                               -D K8 "$TB/tb_bx_latch2.v" "$K8" $BXC

# independent model of the fabric: vectors from the routing table (the published one where it exists)
A16="$OUT/gen/N16_K16/arch.json"
A8="$OUT/gen/N16_K8/arch.json"
if [ -f "$ARCHD/N16_K16.json" ]; then A16="$ARCHD/N16_K16.json"; fi
if [ -f "$ARCHD/N16_K8.json" ]; then A8="$ARCHD/N16_K8.json"; fi
$PY "$TB/bx_model.py" "$A16" "$OUT/k16.hex" --seed 1 --epochs 80 > "$OUT/log/bx_model_k16.log" 2>&1
$PY "$TB/bx_model.py" "$A8" "$OUT/k8.hex" --seed 2 --epochs 80 > "$OUT/log/bx_model_k8.log" 2>&1
$PY "$TB/bx_model.py" "$OUT/gen/N24_K16/arch.json" "$OUT/n24.hex" --seed 3 --epochs 50 > "$OUT/log/bx_model_n24.log" 2>&1
nv() { if [ -f "$1" ]; then wc -l < "$1"; else echo 0; fi; }
sim_check "tb_bx_ref (bx_model) N16 K16"                      -D VEC=\"$OUT/k16.hex\" -D NV=$(nv "$OUT/k16.hex") "$TB/tb_bx_ref.v" "$K16" $BXC $WDR
sim_check "tb_bx_ref (bx_model) N16 K16 STORE=0"              -D TB_STORE0=1 -D VEC=\"$OUT/k16.hex\" -D NV=$(nv "$OUT/k16.hex") "$TB/tb_bx_ref.v" "$K16" $BXC $WDR
sim_check "tb_bx_ref (bx_model) N16 K8"                       -D VEC=\"$OUT/k8.hex\" -D NV=$(nv "$OUT/k8.hex") "$TB/tb_bx_ref.v" "$K8" $BXC $WDR
sim_check "tb_bx_ref (bx_model) N24 K16"                      -D VEC=\"$OUT/n24.hex\" -D NV=$(nv "$OUT/n24.hex") "$TB/tb_bx_ref.v" "$OUT/gen/N24_K16/bx_block.v" $BXC $WDR

# lock-step of ce_slotlat + ce_core against the reference with 1-clock slots (prints "PASS:" / "FAIL" lines)
nsim=$((nsim + 1))
log="$OUT/log/sim_$nsim.log"
if iverilog -g2005 -o "$OUT/log/equiv.vvp" "$TB/tb_slotlat_equiv.v" $REF $CORE > "$log" 2>&1; then
    vvp -n "$OUT/log/equiv.vvp" >> "$log" 2>&1
    rm -f "$OUT/log/equiv.vvp"
    if grep -q '^PASS:' "$log" && ! grep -q '^FAIL' "$log"; then
        report PASS "tb_slotlat_equiv" "$(grep '^PASS:' "$log" | tail -n 1)"
    else
        report FAIL "tb_slotlat_equiv" "$(grep -c '^FAIL cyc' "$log") mismatching cycles (log: out/log/sim_$nsim.log)"
    fi
else
    report FAIL "tb_slotlat_equiv" "compile error: $(grep -m 1 -i error "$log")"
fi

# ---- 4. lint (the hardening flow starts with the same linter)
lint_check() {   # lint_check <name> <verilator arguments...>
    name=$1
    shift
    if verilator --lint-only -Wall "$@" > "$OUT/log/lint.log" 2>&1; then
        report PASS "lint $name" "no warnings"
    else
        report FAIL "lint $name" "$(grep -m 1 -E '^%(Warning|Error)' "$OUT/log/lint.log")"
    fi
}
ALLA="-GA1=1 -GA2=1 -GA3=1 -GA4=1 -GA5=1 -GLC=1 -GLCLR=1 -GWEXT=1"
lint_check "ce_slotlat"                          --top-module ce_slotlat $CORE
lint_check "ce_core E2 (SA=5)"                   --top-module ce_core -GSA=5 $ALLA -GFLOP_MV=0 $CORE
lint_check "ce_core E2 (SA=5) FLOP_MV=1"         --top-module ce_core -GSA=5 $ALLA -GFLOP_MV=1 $CORE
lint_check "ce_core E0 (SA=6, A6=1)"             --top-module ce_core -GSA=6 -GA6=1 $ALLA -GFLOP_MV=0 $CORE
lint_check "ce_eng_lat (E2 = core + slot table)" --top-module ce_eng_lat "$RTL/ce_eng_lat.v" $CORE
lint_check "ce_slotsram (LK=1, A6=1)"            --top-module ce_slotsram -GLK=1 -GA6=1 "$RTL/ce_slotsram.v" $CELLS
lint_check "bx_block N16 K16"                    --top-module bx_block "$K16" $BXC
lint_check "bx_block N16 K8"                     --top-module bx_block "$K8" $BXC
lint_check "bx_block N24 K16"                    --top-module bx_block "$OUT/gen/N24_K16/bx_block.v" $BXC

echo "checks: $npass passed, $nfail failed"
if [ "$nfail" -ne 0 ]; then
    exit 1
fi
exit 0
