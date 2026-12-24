#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# run_emulated.sh [checkout]: test tools/micropython against the RTL of the checkout (default: this one).
# Tools: node 18 or later, npm, verilator, g++, python3, curl. The first run downloads the emulator, the MicroPython
# firmware and the RP2040 boot ROM to out/ (about 1 MB) and checks their SHA-256.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "${1:-$here/../../..}" && pwd)
out=$here/out
package=$root/tools/micropython/examples/tt_um_gaurav5_5_gpihost
top=tt_um_gaurav5_5_gpihost
mkdir -p "$out"

fetch() { # url file sha256
    if [ ! -f "$out/$2" ]; then
        curl -sSfL --retry 5 --retry-all-errors "$1" -o "$out/$2.part"
        mv "$out/$2.part" "$out/$2"
    fi
    echo "$3  $out/$2" | sha256sum --check --quiet
}

commit=9a7aed3e0b9762e7097f9481dd038a42bf0cffaa
fetch https://micropython.org/resources/firmware/RPI_PICO-20260824-v1.29.0.uf2 micropython.uf2 \
    e1160e602e277d85920adb5fe741435edccba9ba6ecadc85fdab75252eeff4e9
fetch "https://raw.githubusercontent.com/wokwi/rp2040js/$commit/demo/bootrom.ts" bootrom.ts \
    99f8a1f813ce3aa9415884de3fb6c5b962d3c6fa0394b05413ad3c7b3c39ec62
if [ ! -d "$out/node_modules/rp2040js" ]; then
    npm install --prefix "$out" --ignore-scripts --no-audit --no-fund --silent rp2040js@1.4.4
fi

# the RTL of info.yaml as a Node module
sources=()
for file in $(sed -n '/^ *source_files:/,/^[^ ]/s/^ *- *"\([^"]*\)".*/\1/p' "$root/info.yaml"); do
    sources+=("$root/src/$file")
done
sources+=("$root"/test/models/*.v)
node_include=$(dirname "$(dirname "$(readlink -f "$(command -v node)")")")/include/node
rm -rf "$out/obj" # a stale model must never stand in for changed RTL
verilator --cc --build -j 4 -O3 --output-split 5000 -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN --no-timing -DSIM -DFUNCTIONAL \
    --x-initial unique --top-module "$top" -I"$root/src" -CFLAGS -fPIC --Mdir "$out/obj" "${sources[@]}" \
    > "$out/verilator.log" 2>&1 || { tail -n 20 "$out/verilator.log"; exit 1; }
g++ -O2 -shared -fPIC -I"$node_include" -I"$out/obj" -I"$(verilator --getenv VERILATOR_ROOT)/include" \
    "$here/chip_addon.cc" "$out"/obj/V"$top"__ALL.a "$out/obj/libverilated.a" -o "$out/chip.node"

failed=0
report() { # name status
    if [ "$2" -eq 0 ]; then
        echo "PASS $1"
    else
        echo "FAIL $1"
        failed=$((failed + 1))
    fi
}

# the packed programs are what the toolchain writes today
for pair in "$package/programs/toggle.json toggle.hex" "$root/docs/examples/uart.json uart.hex"; do
    read -r manifest hex <<< "$pair"
    status=0
    PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$root/tools" python3 -m gpihost.cli pack "$manifest" -o "$out/$hex" || status=1
    cmp -s "$out/$hex" "$package/programs/$hex" || status=1
    report "$hex is current" "$status"
done

# Each run is one process with its own board and chip; at most JOBS at a time.
emulate() { # name test options...
    local name=$1 test=$2 status=0
    shift 2
    node "$here/emulate.mjs" "$out" "$package" "$here/device/$test.py" "$@" > "$out/$name.log" 2>&1 || status=$?
    echo "$status" > "$out/$name.status"
}
jobs_limit=${JOBS:-4}
names=()
start() {
    while [ "$(jobs -rp | wc -l)" -ge "$jobs_limit" ]; do
        wait -n || true
    done
    names+=("$1")
    rm -f "$out/$1.status"
    emulate "$@" &
}
sent=$(python3 -c 'print(bytes(range(64, 124)).decode())') # what send_stream() sends
start run-2mhz run_2mhz --uart "GPI${sent:0:32}GPI${sent:0:32}"
start uart-50mhz uart_50mhz --uart G
start toggle-50mhz toggle_50mhz
start stream-50mhz-delay-2 stream_50mhz --chip-delay 2
start stream-50mhz-delay-5 stream_50mhz --chip-delay 5
start noise-50mhz noise_50mhz --fault noise
start write-50mhz write_50mhz --uart "$sent" --gapless
start write-noise-50mhz write_50mhz --uart "$sent" --gapless --fault noise --noise-after 130
start write-1mhz write_1mhz
start record-1mhz record_1mhz
start pins-1mhz pins_1mhz
start long-50mhz long_50mhz
start api-2mhz api_2mhz
start select-2mhz select_2mhz
for delay in 2 3 4 5; do
    start "link-50mhz-delay-$delay" link_50mhz --chip-delay "$delay"
done
# the test must be able to fail: a dead chip, data three clocks late, and bytes sent with pauses
start fault-dead link_50mhz --fault dead
start fault-din link_50mhz --fault din
start fault-pauses pauses_50mhz --uart "${sent:0:8}" --gapless
wait

for name in "${names[@]}"; do
    status=$(cat "$out/$name.status")
    case $name in
    fault-*)
        # a run that broke for another reason does not count as a caught fault
        if [ "$status" -ne 0 ] && grep -q "^LinkError\|^FAIL no pause" "$out/$name.log"; then
            report "$name is caught" 0
        else
            report "$name is caught" 1
        fi
        ;;
    *)
        if [ "$status" -ne 0 ]; then
            tail -n 20 "$out/$name.log"
        fi
        report "$name ($(grep -c '^PASS' "$out/$name.log" || true) checks)" "$status"
        ;;
    esac
done

if [ "$failed" -ne 0 ]; then
    echo "RESULT: FAIL ($failed)"
    exit 1
fi
echo "RESULT: PASS"
