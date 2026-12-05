#!/usr/bin/env bash
# sim.sh: kept at this path for existing callers. The wrapper itself is tools/run_verilog_testbench.sh.
exec "$(cd "$(dirname "$0")/../../../.." && pwd)/tools/run_verilog_testbench.sh" "$@"
