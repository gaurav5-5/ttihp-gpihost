# tools/verify/top: checks of the chip top

What it proves, for the GPIHost top in `src/` (module `tt_um_gaurav5_5_gpihost`):

1. Verilator lint (`-Wall`) of the whole top has no warning, as built (`N_SRAM=1`), with the 2-word FIFO option (`-GFD=2`),
   and with dual-SRAM parameterization (`-GN_SRAM=2`).
2. `test/smoke.trace`, the frame list the cocotb test sends, is exactly what the toolchain in `tools/gpihost` writes
   for the smoke program (`make_smoke_trace.py`: E0 and E2 programs, a one-flip-flop LUT fabric design, pin matrix,
   E0 to E2 pipe, soft reset, run). The same holds for `test/smoke_e0.trace`, the frames of the test's E0 stage (a
   UART transmitter on E0 with its line on `uo_out[2]`, three bytes in the E0 TX FIFO).
3. yosys elaborates the top (`hierarchy -check`, `proc`, `flatten`) with the hand-placed library cells as black boxes
   (`cells_bb.v`).
4. The elaborated top has 116 hold-delay cells `sg13cmos5l_dlygate4sd3_1` (`u_wdr_dly`, the latch write-data stages for
   `E0`, `E2`, `u_bx`, and `u_pinmat`), zero `sg13cmos5l_IOPad*` cells, and one SRAM macro instance (`check_dly.py`). On
   gate-level synthesis and post-route
   netlists (`.nl.v` and `.pnl.v`), `check_dly.py` also verifies that every `u_wdr_dly` cell retains master
   `sg13cmos5l_dlygate4sd3_1` (ignoring unrelated hold-repair buffers), traces upstream to `wdr_neg[k]`, reaches at
   least one `sg13cmos5l_dlhq_*` latch `.D` pin in every active stage, and has zero bypass paths:
   `check_dly.py <netlist.v> [--expect N] [--allow-unconnected-stage STAGE]`. Unit tests live in `test_check_dly.py`.
5. `test/tb_xinit.v`, a Verilog test bench of the top, passes in its two modes and fails in its negative check:
   - With the clock stopped, every latch unknown and the SRAM filled with non-zero words, `rst_n = 0` alone holds
     `uio_oe`, `uio_out` and `uo_out` at 0 before any clock edge.
   - Latch words of E0, E2, the LUT fabric and the pin matrix (a chosen set, not all of them) are filled with
     non-zero patterns over the host link, the chip is reset, and `test/smoke.trace` is loaded through the pins. With `TB_LCLR=1` the clear sweep
     after reset has zeroed the words first; with `TB_LCLR=0` the sweep is off, the patterns survive the reset, and
     the load alone must overwrite them. The loaded program must then run.
   - With `TB_LCLR=0` and `TB_SKIP_OVERWRITE=1` the load of the LUT fabric is left out, and the test bench must
     report a failure. This shows that it can see a word that was not overwritten.

Command (from anywhere): `tools/verify/top/run_top_checks.sh`. It prints one line per check and
`checks: N passed, M failed`, and exits non-zero on any failure. Outputs go to `tools/verify/top/out/`.

Needs on `PATH`: `verilator`, `iverilog`, `vvp`, `python3` with the packages `tools/gpihost` needs, `yowasp-yosys` or
`yosys`. No PDK: the SRAM and delay-cell models are the copies in `test/models/`.
Run time: about 40 seconds.

Limits: the only simulation here is `tb_xinit.v`. The other behaviour of the top (stopped-clock power-on safety of
every output and output enable, program load over the host link with every frame answered `0xA5`, E2 toggling a pin, the LUT fabric passing
a signal, a word crossing the E0 to E2 pipe) is checked by the cocotb test in `test/` (`cd test && make`), which
replaces the earlier Verilog smoke testbench: every check of that testbench is in the cocotb test. The delay-cell
count of 116 is that of the current `1 + 1 + LUT` top; another sizing point may pass `--expect`.

## Planted faults: `run_mutants_top.py`

`run_mutants_top.py [-j N] [ID-REGEX]` measures how much of the wiring in `src/project.v` the chip-level tests see.
It plants 74 one-line faults (a swapped pin, a tied-off strobe, a wrong index), one at a time, each in its own copy of
the tree under `out/mut/`, and runs `run_top_checks.sh` and the cocotb test of `test/` on that copy. One line per
fault:

- `KILLED-SIM`: `tb_xinit.v` or the cocotb test fails.
- `KILLED-STATIC`: only lint or the cell count fails.
- `SURVIVED`: every check passes. The tree of a survivor is kept in `out/mut/<id>/` with its logs.
- `ERROR`: the fault could not be applied or the copy does not compile.

The last line is `mutants: ...`. The exit status is 0 only when no fault survives and none is in error. It needs
what `run_top_checks.sh` needs, plus `make` and cocotb. Run time: about 20 minutes with `-j 6`.

Result on 10 Dec 2026: 32 killed by simulation, 17 by a static check only, 25 survived, of 74. The survivors are
faults in paths that no chip-level test drives: status reads of the pins and of the RX shift registers, the six
input-only pins, the soft reset of each block, the peer inputs, the event inputs of the LUT block, the tie-offs at
the place of the absent engine E1, and the clear sweep of E0 and E2. The block and protocol suites test these
functions, but on their own harness, not on `src/project.v`. One survivor cannot be seen in RTL simulation at all:
E0 taking write data that bypasses its delay cells. `check_dly.py` sees that on a laid-out netlist, not on the
elaborated one.
