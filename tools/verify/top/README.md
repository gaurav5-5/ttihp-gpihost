# tools/verify/top: checks of the chip top

What it proves, for the GPIHost top in `src/` (module `tt_um_gaurav5_5_gpihost`):

1. Verilator lint (`-Wall`) of the whole top has no warning, as built (`N_SRAM=1`), with the 2-word FIFO option (`-GFD=2`),
   and with dual-SRAM parameterization (`-GN_SRAM=2`).
2. `test/smoke.trace`, the frame list the cocotb test sends, is exactly what the toolchain in `tools/gpihost` writes
   for the smoke program (`make_smoke_trace.py`: E0 and E2 programs, a one-flip-flop LUT fabric design, pin matrix,
   E0 to E2 pipe, soft reset, run). The same holds for `test/smoke_e0.trace`, the frames of the test's E0 stage (a
   UART transmitter on E0 with its line on `uo_out[2]`, three bytes in the E0 TX FIFO). Every `test/paths_*.trace`,
   the scenario files of the path tests (`make_path_traces.py`, below), is also what the generator writes now, and
   `test/` holds no other `paths_*.trace`.
3. yosys elaborates the top (`hierarchy -check`, `proc`, `flatten`) with the hand-placed library cells as black boxes
   (`cells_bb.v`).
4. The elaborated top has 116 hold-delay cells `sg13cmos5l_dlygate4sd3_1` (`u_wdr_dly`, the latch write-data stages for
   `E0`, `E2`, `u_bx`, and `u_pinmat`), zero `sg13cmos5l_IOPad*` cells, and one SRAM macro instance (`check_dly.py`). On
   gate-level synthesis and post-route
   netlists (`.nl.v` and `.pnl.v`), `check_dly.py` also verifies that every `u_wdr_dly` cell retains master
   `sg13cmos5l_dlygate4sd3_1` (ignoring unrelated hold-repair buffers), traces upstream to `wdr_neg[k]`, reaches at
   least one `sg13cmos5l_dlhq_*` latch `.D` pin in every active stage, and has zero bypass paths:
   `check_dly.py <netlist.v> [--expect N] [--allow-unconnected-stage STAGE]`. On the elaborated top, `--latch-stage
   PREFIX=STAGE` (given for E0 core, E2, the LUT block and the pin matrix) also requires that every latch of the block
   takes all its data bits from the delay cells of the block's own stage and from no other net: the unstaged write
   data of the bridge, or the stage of another block, is a failure. RTL simulation cannot see that, because the stage
   only moves the data in time. Unit tests live in `test_check_dly.py`.
5. `test/tb_xinit.v`, a Verilog test bench of the top, passes in its two modes and fails in its negative check:
   - With the clock stopped, every latch unknown and the SRAM filled with non-zero words, `rst_n = 0` alone holds
     `uio_oe`, `uio_out` and `uo_out` at 0 before any clock edge.
   - Latch words of E0, E2, the LUT fabric and the pin matrix (a chosen set, not all of them) are filled with
     non-zero patterns over the host link, the chip is reset, and `test/smoke.trace` is loaded through the pins. With `TB_LCLR=1` the clear sweep
     after reset has zeroed the words first; with `TB_LCLR=0` the sweep is off, the patterns survive the reset, and
     the load alone must overwrite them. The loaded program must then run.
   - With `TB_LCLR=0` and `TB_SKIP_OVERWRITE=1` the load of the LUT fabric is left out, and the test bench must
     report a failure. This shows that it can see a word that was not overwritten.

`check_sram_gap.py <macro.gds>` is run by hand, because it needs the PDK and the Python module `klayout`. It reads the GDS of the SRAM
and checks that no Metal4 or via lies under or beside a supply stripe where the stripe crosses from the `VDD!` to the `VDDARRAY!` columns
(see `gpih_bridge_gap` in `src/pdn_cfg.tcl`).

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

Result on 24 Dec 2026, with the test `test_path_control`: 68 killed by simulation, 5 by a static check only (P06 and A16
by lint, both equivalent; A03, H04 and H05 by the elaborated design), 1 survived (N02), of 74. The new test kills H03,
H06, F02, F03, B01 and B03, which only lint caught before.

Result on 10 Dec 2026, before the path tests: 32 killed by simulation, 17 by a static check only, 25 survived, of 74.
The survivors were faults in paths that no chip-level test drove.

Result on 12 Dec 2026, with the path tests of `test/test_paths.py`: 62 killed by simulation, 11 by a static check only,
1 survived, of 74. Run time 1338 s with `-j 6`. The 25 former survivors:

- Killed by simulation (24): H07, H08, P01 (`test_path_events`); N01, N04, N05, L02, L03, L05, L06 (`test_path_events`,
  some also by other path tests); N06 (`test_path_pads`); R01, R02, R03 (`test_path_peers`); A02, B02, B09, B10, L04,
  L08, A17 (`test_path_reset`); A05 (`test_path_drive`); A12 (reset, drive and lookup tests).
- Killed by a static check (1): A03, E0 latches taking the write data of the absent engine E1 instead of the delay
  cells of E0. RTL simulation cannot see it: the stage only moves the data in time, and the unstaged data is stable
  while the latch is open. `check_dly.py --latch-stage` now checks, on the elaborated top, that every latch of the E0
  core, E2, the LUT block and the pin matrix takes its data from the delay cells of its own stage.
- Still alive (1): N02, the absent engine E1 asking for the SRAM all the time at low priority. Reading the RTL
  (`ce_sramarb.v`): such a request wins the SRAM port only in clocks where E0 does not ask, and E0 takes the data of every
  read in the clock after its own grant, so the reads that E1's request causes are never seen by E0. The effect is on
  the SRAM macro enable and address, which are not pins. A test at the pins cannot kill it: the values of
  `uo_out`, `uio_out` and `uio_oe` over the whole run of the planted tree and of the base tree were compared in the
  waveforms and are identical. It is what a simulation of
  the SRAM macro signals would kill, not a pin test.

The expected values of the path tests come from `tools/gpihost/gpmodel.py` (`GPIHostOracle`), not from the RTL. Limit
of the model: its SRAM starts empty and the RTL SRAM is not cleared by a hard reset, so the busy bit of E0 after a
hard reset and a run with no slot write differs between the two. The reset scenario does not read that bit.

## Path tests: `make_path_traces.py`

`make_path_traces.py <dir>` writes `paths_<name>.trace` (events, peers, pads, reset, drive, lookup, control) into `<dir>`. Each
scenario drives a fresh model `GPIHostOracle(n_sram=1)` with the same host frames that go to the chip, lets it settle,
and writes the expected pin levels and status words as `chk` and `rd` lines. A value is written only if it does not
change in 400 more clocks of the model. `run_top_checks.sh` compares each committed file in `test/` with what the
generator writes. The player is `test/hostlib.py`, the test cases are in `test/test_paths.py`; the trace format is in
the docstring of `hostlib.py`. The tests use the pins only, so they also run on the gate-level netlist (checked on the
netlist of the signed-off layout: 8 of 8 test cases pass).
