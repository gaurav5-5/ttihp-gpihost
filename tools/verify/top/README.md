# tools/verify/top: checks of the chip top

What it proves, for the GPIHost top in `src/` (module `tt_um_gaurav5_5_gpihost`):

1. Verilator lint (`-Wall`) of the whole top has no warning, as built and with the 2-word FIFO option (`-GFD=2`).
2. `test/smoke.trace`, the frame list the cocotb test sends, is exactly what the toolchain in `tools/gpihost` writes
   for the smoke program (`make_smoke_trace.py`: E0 and E2 programs, a one-flip-flop LUT fabric design, pin matrix,
   E0 to E2 pipe, soft reset, run). The same holds for `test/smoke_e0.trace`, the frames of the test's E0 stage (a
   UART transmitter on E0 with its line on `uo_out[2]`, three bytes in the E0 TX FIFO).
3. yosys elaborates the top (`hierarchy -check`, `proc`, `flatten`) with the hand-placed library cells as black boxes
   (`cells_bb.v`).
4. The elaborated top has 148 hold-delay cells `sg13cmos5l_dlygate4sd3_1` (the latch write-data stages) and one SRAM
   macro instance (`check_dly.py`). The same script checks the netlist of a layout run, where the flow must have kept
   every delay cell: `check_dly.py <netlist.v> [--expect N]`.

Command (from anywhere): `tools/verify/top/run_top_checks.sh`. It prints one line per check and
`checks: N passed, M failed`, and exits non-zero on any failure. Outputs go to `tools/verify/top/out/`.

Needs on `PATH`: `verilator`, `python3` with the packages `tools/gpihost` needs, `yowasp-yosys` or `yosys`. No PDK.
Run time: about 5 seconds.

Limits: no simulation here. The behaviour of the top (stopped-clock power-on safety of every output and output
enable, program load over the host link with every frame answered `0xA5`, E2 toggling a pin, the LUT fabric passing
a signal, a word crossing the E0 to E2 pipe) is checked by the cocotb test in `test/` (`cd test && make`), which
replaces the earlier Verilog smoke testbench: every check of that testbench is in the cocotb test. The delay-cell
count of 148 is that of the current top; another sizing point may need `--expect`.
