#!/usr/bin/env bash
# run_all.sh : run every protocol scenario on the Python chip model and on the RTL, check both against the protocol
# reference checkers, compare them clock by clock, prove the checks can fail, and map the LUT glue onto the bx_block.
# One line per check, then "TOTAL: <n> PASS, <m> FAIL"; exit status 1 if any check failed.
# Order: gen_vectors.py per scenario (writes out/vectors/<name>/), then tests/test_checks.py (reads those vectors, so it
# runs after them), then tests/test_short_slots.py (model against RTL on slots too short for the slot-table
# prefetch), then lut/map_luts.py. Full output goes to out/run_all.log.
# Needs on PATH: python3 (with the repository venv active), iverilog, vvp, yowasp-yosys or yosys.
# Needs in the environment: PDK_ROOT and PDK (the SRAM macro simulation models).
# Usage: tools/verify/protocols/run_all.sh [--no-rtl]
here=$(cd "$(dirname "$0")" && pwd)
for t in python3 iverilog vvp; do
    if ! command -v "$t" >/dev/null 2>&1; then
        echo "run_all.sh: $t not found on PATH (activate the repository venv and install Icarus Verilog)"
        exit 2
    fi
done
if ! command -v yowasp-yosys >/dev/null 2>&1 && ! command -v yosys >/dev/null 2>&1; then
    echo "run_all.sh: neither yowasp-yosys nor yosys found on PATH"
    exit 2
fi
if [ -z "$PDK_ROOT" ] || [ -z "$PDK" ]; then
    echo "run_all.sh: set PDK_ROOT and PDK (for example PDK=ihp-sg13cmos5l) for the SRAM simulation models"
    exit 2
fi
mkdir -p "$here/out"
log="$here/out/run_all.log"
: > "$log"
scenarios="uart9_multidrop spi_target_lookup onewire_target ws2812_forward usb_ls_se0 manchester_rx_1m
manchester_rx_10m_e2_40mhz manchester_rx_10m_e2_60mhz concurrent bridge_uart_to_spi mil1553_rx
manchester_tx_10m_e0_40mhz manchester_tx_10m_e0_60mhz"
npass=0
nfail=0
t0=$(date +%s)
for s in $scenarios; do
    if python3 -B "$here/gen_vectors.py" "$s" "$@" >>"$log" 2>&1; then
        echo "$s PASS"
        npass=$((npass + 1))
    else
        echo "$s FAIL (see out/run_all.log)"
        nfail=$((nfail + 1))
    fi
done
if python3 -B "$here/tests/test_checks.py" >>"$log" 2>&1; then
    echo "check-selftest PASS"
    npass=$((npass + 1))
else
    echo "check-selftest FAIL (see out/run_all.log)"
    nfail=$((nfail + 1))
fi
if python3 -B "$here/tests/test_short_slots.py" >>"$log" 2>&1; then
    echo "short-slots-model-rtl PASS"
    npass=$((npass + 1))
else
    echo "short-slots-model-rtl FAIL (see out/run_all.log)"
    nfail=$((nfail + 1))
fi
if python3 -B "$here/lut/map_luts.py" >>"$log" 2>&1; then
    echo "lut-glue-mapping PASS"
    npass=$((npass + 1))
else
    echo "lut-glue-mapping FAIL (see out/run_all.log)"
    nfail=$((nfail + 1))
fi
echo "TOTAL: $npass PASS, $nfail FAIL ($(( $(date +%s) - t0 )) s)" | tee -a "$log"
if [ "$nfail" -ne 0 ]; then
    exit 1
fi
exit 0
