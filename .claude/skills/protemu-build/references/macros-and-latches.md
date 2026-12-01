# SRAM macros and latch arrays

Read this before you add an SRAM macro or a latch array to a design. Both need settings the default Tiny Tapeout flow does not have.

## Contents

1. SRAM macros: what the PDK offers
2. SRAM macros: RTL and simulation
3. SRAM macros: flow configuration
4. Latch arrays

## 1. SRAM macros: what the PDK offers

An SRAM macro is a ready-made memory block from the factory. It stores a bit in about 4.87 µm², against about 83 µm² for a flip-flop and 33 to 46 µm² for a latch, so any table of more than a few hundred bits belongs in one.

Files, per macro, under `$PDK_DIR/libs.ref/sg13cmos5l_sram/`: `gds/` (layout), `lef/` (outline and pins), `lib/` (timing, three corners), `cdl/` (netlist for LVS), `verilog/` (simulation model), `doc/`.

30 macros exist. Names read `RM_IHPSG13_<ports>_<words>x<bits>_<c>_bm_bist`: `1P` single port, `2P` two port. Examples: `RM_IHPSG13_1P_256x32_c2_bm_bist`, `RM_IHPSG13_1P_512x32_c2_bm_bist`, `RM_IHPSG13_1P_1024x32_c2_bm_bist`, `RM_IHPSG13_2P_512x32_c2_bm_bist`. List them with `ls $PDK_DIR/libs.ref/sg13cmos5l_sram/lef`.

Sizes used so far (from the LEFs): 512x32 is 416.64 x 191.34 µm (79,720 µm²), 256x32 is 416.64 x 118.78 µm (49,488 µm²). The tile's core is about 1,721 x 707 µm, so macros take a large share: each one costs logic area, and the routing space around its pin face too.

Timing to remember: the output appears 6.4 to 6.7 ns after the clock edge at the slow corner (512 words), which is a third of a 20 ns clock before any logic. Read the `.lib` for the macro you choose.

## 2. SRAM macros: RTL and simulation

Working example: `agents/probe/sram-3x/src/project.v` and `src/sram_bb.v`.

- **Instantiate the macro by name** and connect every pin. Unused test pins are tied off: `A_BIST_CLK`, `A_BIST_EN`, `A_BIST_MEN`, `A_BIST_WEN`, `A_BIST_REN` to 0, `A_BIST_ADDR`, `A_BIST_DIN`, `A_BIST_BM` to 0. `A_BM` is the per-bit write mask (`32'hFFFFFFFF` writes all bits). The probe ties `A_DLY` to 1.
- **Black box for synthesis and lint.** Yosys must not try to build the memory. Add a file like `sram_bb.v` that declares the macro with `(* blackbox *)` and only its ports, wrapped in `` `ifndef SIM `` so simulation does not see it. List it in `info.yaml` `source_files`.
- **Instance names matter**: the names in the RTL (`sram0`, `sram1`, ...) are the keys used in `config.json`.
- **Simulation** uses the PDK's behavioural models, compiled with `-DSIM -DFUNCTIONAL`:

  ```bash
  V=$PDK_DIR/libs.ref/sg13cmos5l_sram/verilog
  iverilog -g2005 -Wall -DSIM -DFUNCTIONAL -o sim.vvp tb.v project.v \
      $V/RM_IHPSG13_1P_512x32_c2_bm_bist.v $V/RM_IHPSG13_1P_core_behavioral_bm_bist.v
  ```

  The per-macro file is a wrapper; `RM_IHPSG13_1P_core_behavioral_bm_bist.v` holds the behaviour and is needed with it. `agents/probe/sram-3x/test/run_sim.sh` is the tested form.
- `synth_area.sh` on a design with macros reports the logic only; the black boxes have no area there. Add the macro area from the LEF by hand and say so.

## 3. SRAM macros: flow configuration

The flow has to be told where each macro sits and how its supply pins reach the power grid. The second part is the hard one: the macro's supply pins are narrow vertical columns, and a power stripe that misses them leaves the macro unpowered (the flow then stops, or worse, reports an island). Copy the working recipe; do not derive it again unless the macro family changes.

Start from `agents/probe/sram-3x/src/config.json` and `src/pdn_cfg.tcl`. The keys:

| Key | What to set |
|---|---|
| `MACROS` | one entry per macro type: `instances` (name, `location` [x, y] in µm, `orientation`), and the PDK files `gds`, `lef`, `spice` (the `cdl`), `lib` per corner pattern (`*_typ_*`, `*_fast_*`, `*_slow_*`), written as `pdk_dir::libs.ref/sg13cmos5l_sram/...` |
| `PDN_MACRO_CONNECTIONS` | two lines per instance: `"sram0 VPWR VGND VDD! VSS!"` and `"sram0 VPWR VGND VDDARRAY! VSS!"` |
| `PDN_CFG` | `"dir::pdn_cfg.tcl"`: the Tcl power script (taken unchanged from a public entry, Apache-2.0, header kept) |
| `FP_PDN_VPITCH` 67.44, `FP_PDN_VWIDTH` 2.1, `FP_PDN_VSPACING` 3.52, `FP_PDN_VOFFSET` 40.2 | stripe grid matched to the x32 macros' supply columns. Valid for the placement below; a different x position needs a new offset |
| `RUN_KLAYOUT_DRC` 1, `ERROR_ON_KLAYOUT_DRC` 1, `KLAYOUT_DRC_RUNSET` | DRC inside the flow, as the probe does |
| `RUN_MAGIC_DRC` 0, `ERROR_ON_ILLEGAL_OVERLAPS` 0 | as in the probe |

Placement rules that the recipe depends on:

- Orientation `FS` (flipped, pins up) for macros at the bottom edge and `N` (pins down) for macros above; the Tcl script accepts only these two.
- x position 3.36 plus a whole multiple of the stripe pitch 67.44, so the same stripe grid lands on every macro's columns (the probe uses 3.36 and 3.36 + 8 x 67.44 = 542.88). y a multiple of the row height 3.78.
- Leave a corridor between macro columns for routing: a competitor found 31 µm failed and 81 µm routed; the probe leaves 122.9 µm.
- **Put all macros in one row at the bottom edge, logic in one open region above them.** Do not stack a second macro row: it walls off the logic near the pads from the logic at the macro pin faces. Measured (probe `sram-e2`, four macros in two rows, 1 Dec 2026): global-route overflow 419 with under 28 % track usage, 54 % of it on blocked tracks over the macros and 27 % on the pin faces, carried by 6 to 16 nets that cross a macro; detailed routing then ends with 50 to 55 shorts after 70 to 85 min. Lower density did not cure it (450 / 198 / 1,362 at 50 / 40 / 30 %), and extra `ROUTING_OBSTRUCTIONS` changed nothing because the macro LEF already blocks the area. The one-row layout (`agents/probe/fit`) reaches overflow 0 with 2 and with 3 macros.
- **Global-route overflow must be 0 before a full route is worth running.** With `GRT_ALLOW_CONGESTION` 1 the flow carries overflow on into detailed routing, which grinds for an hour and ends in shorts. Run `--to OpenROAD.STAMidPNR-3` first (minutes) and read the GRT table. To see where overflow lies, replay the global-routing step with `-congestion_report_file` (`agents/probe/sram-e2-dens/cgmap.tcl`, `cgmap_classes.py`).
- The 512x32 and 256x32 macros share width and column pattern. Another family (x8, x16, x64, two-port) needs its columns read from the LEF and the numbers derived again; `agents/probe/sram-3x/check_stripes.py` recomputes the stripe-in-column check from the LEFs, and the README there explains the arithmetic.

Check the power hookup alone before spending a full run:

```bash
/storage/devel/etc/protemu/tools/harden_timed.sh <working-copy> <tag>-pdn --to Checker.PowerGridViolations
grep -c "LOOMPDN BAD" <working-copy>/logs/<tag>-pdn.flow.log      # must be 0
grep "stripe(s)" <working-copy>/logs/<tag>-pdn.flow.log           # one line per supply pin, 3 per macro
```

Verified on this host for four macros: 12 of 12 supply pins with 6 stripes each, no `LOOMPDN BAD`, 0 power-grid violations, 28 s.

The full run of that probe (`sram-3x`, tag `sram3x-20`, 20 ns, 1 Dec 2026) also passed: all 72 steps in 12 min 49 s, routing DRC 0, in-flow KLayout DRC 0 (6.5 min of the run, 5.1 GB peak), LVS match, no setup or hold violation at any corner. The loop from a macro's output to its own address through one multiplexer has +12.3 ns of slack at the slow corner (about 130 MHz). What it showed besides:

- **Macros cost hold buffers.** 284 macro input pins failed hold after the clock tree and were fixed with 291 buffers, 20% of that small design's cell area. Budget for it.
- Max-capacitance and max-slew warnings on macro `A_DOUT` pins (0.07 to 0.10 pF against a 0.064 pF limit). The flow continues; buffer macro outputs close to the macro.
- 51 Magic "illegal overlap" messages (the macro's Metal4 obstruction under the power stripes); expected with this recipe, KLayout DRC is clean.
- LVS treats each macro as an empty box, so it may not catch swapped macro pins. Simulation with the PDK models is the check for that.

Not yet verified here: the Tiny Tapeout precheck on a layout with macros, a gate-level simulation, a 16.67 ns run. If the Tcl method fails on a newer LibreLane, `agents/probe/sram-3x/variants/official-plugin/` holds the method of the official Tiny Tapeout SRAM example.

In the timing reports, read the paths that start at `sramN/A_DOUT[*]` and those that end at `sramN/A_ADDR[*]` or `A_DIN[*]`, at the slow corner for setup and for hold as well (the macro's hold requirement is up to 1.38 ns).

## 4. Latch arrays

A latch stores one bit in less area than a flip-flop (30.84 against 48.99 µm² per cell), so small configuration tables are built from latches. The default flow fights them in three places. Working example: `agents/claude-sonnet-o/work/latch_table/` (`latch_words.v`, `pnr.sdc`, README).

**RTL pattern** (one word of the table):

- Register the write data once in flip-flops.
- One clock gate per word, `sg13cmos5l_lgcp_1`, instantiated by hand inside `` `ifdef SYNTHESIS ``, with a behavioural equivalent in the `` `else `` branch for simulation and lint. Do not drive latch gates from plain decode logic: a decode glitch writes a word.
- The storage is an inferred latch (`always @* if (gclk) mem = wdata_q;`) between `/* verilator lint_off LATCH */` and `/* verilator lint_on LATCH */`.
- Latches have no reset. The host writes every word before anything reads it.

**The three places the flow objects, and the answer to each:**

1. **Lint.** The flow has `LINTER_ERROR_ON_LATCH` on. The inline waiver pair is what lets intended latches through. Unintended latches (a missing `else`) still fail, which is what you want.
2. **Timing repair.** Latch data pins show 0.000 slack by design, and the post-clock-tree resizer will work on them for hours (a competitor measured 3 h 21 min against 9.5 s with the fix). Set in `src/config.json`:
   - `PNR_SDC_FILE`: a copy of LibreLane's `base.sdc` plus one line, `set_false_path -setup -to [all_registers -level_sensitive -data_pins]` (ready-made: `latch_table/pnr.sdc`, copied from LibreLane 3.1.0.dev4);
   - `SIGNOFF_SDC_FILE`: the plain `base.sdc`, so sign-off timing still checks everything.
3. **Density and routing.** Latch arrays with a read multiplexer are wire-heavy and Metal3 fills first. Start `PL_TARGET_DENSITY_PCT` near 42, not 60. **Leave `DRT_OPT_ITERS` at the flow default (64).** The recipe we copied set it to 8 "so a hopeless route ends early"; measured here, 8 stops the router one pass short on the gated-clock nets (each drives 64 latch gate pins): 41 routing errors and an LVS mismatch on one of those nets, while the default clears them at pass 9 and LVS matches.

**Checks after a run:**

- The netlist still has the latches and one clock gate per word. Count cells: `synth_area.sh -D SYNTHESIS ...` reports `latches=`; in the flow, look at the synthesis step's cell report. If the count is lower, something was optimised away because its output was not used.
- Confirm the real clock gate was used, not the behavioural branch: yosys defines `SYNTHESIS` itself, but verify by finding `sg13cmos5l_lgcp_1` in the netlist.
- Read flop-to-flop slack and the hold report of the array. Ignore the 0.000 on latch data pins.

Measured (`[VERIFIED-LOCAL]`): in synthesis a 32 x 64 table is 67,557 µm² write-only (33.0 µm² per bit) and 94,203 µm² with a 32:1 read port (46.0 per bit).

Verified through our whole flow, 1 Dec 2026 (probe `agents/probe/latch-table/`, run `lt-drt64`, 2,048 latches, 32 clock gates, 20 ns): lint passes with the inline waivers and `LINTER_ERROR_ON_LATCH` left on; the post-clock-tree resizer takes 5 s with `pnr.sdc`; all latches and one `sg13cmos5l_lgcp_1` per word are in the flow netlist; global-route overflow 0; routing DRC 0; KLayout DRC 0; LVS match; antenna 0; hold +0.61 / +0.28 / +0.09 ns (slow / typ / fast). Placed, the whole probe is 62 µm² per stored bit, and it needs almost no hold buffers (68, under 1 % of cell area, against 12 to 17 % in flip-flop designs). Two things to know when reading its timing: the standard report shows setup 0.000 on every latch data pin (time borrowing, by design), so query the flop-to-latch, latch-to-flop and flop-to-flop paths by name (`agents/probe/latch-table/src/latch_paths.tcl`). Run that query only as an STA-only step on a copy of a finished run (`-c STA_EXTRA_CORNER_TCL_FILE=<file inside the working copy>` with `--to OpenROAD.STAPostPNR`), never inside a flow run: the flow executes the file at every STA step, and on a design with 5,784 latches one mid-flow step took 11 min 42 s instead of 50 s; and a latch has no reset, so either the host writes every word or the design sweeps all words to 0 while reset is held, which needs a clock edge during reset (`agents/probe/fit-cl/`, board [139]). Not verified: the Tiny Tapeout precheck on a latch design.

Two limits found on the first real latch design (three engines, 5,784 latches, run `agents/probe/fit-cl/wc/C5L-n3/runs/C5L-n3-full`, board [158]). First, the probe had no path from a latch into a flip-flop, the engine has: write-data flip-flop, through the transparent latch, through logic, into a flip-flop, checked as ONE cycle. With time borrowing this failed setup at the slow corner by 1.72 ns on 145 endpoints, while routing DRC, KLayout DRC and LVS were clean. So a latch word that feeds logic needs either a design rule that the word is never written and used in the same cycle, stated in the SDC as a multicycle or false path from the write-data flip-flops and justified in the RTL, or a longer clock. Neither has been tried here. Second, for setup on a latch design the flow's own `summary.rpt` and `max.rpt` are the authority: a `find_timing_paths -from <latch clock pin>` query starts at the opening edge and leaves out the time borrowed on the D side, so it showed +3.25 ns on the paths that really fail by 1.72 ns. Use the path query for flop-to-latch and flop-to-flop only.
