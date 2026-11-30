# Hardening: from Verilog to a layout

Read this before you prepare or launch a hardening run.

## Contents

1. Working copies
2. Launching a run
3. Useful LibreLane arguments
4. Reading a finished run
5. The DRC rule and the precheck
6. Gate-level test
7. When the flow stops

## 1. Working copies

A working copy is a small project root of its own. The harness checks for `info.yaml` and `tt/tt_tool.py`.

```
agents/probe/<name>/
  info.yaml          tiles "8x4", top_module, source_files (must list every file in src/ that is compiled)
  src/config.json    flow settings (start from the main tree's src/config.json)
  src/*.v            the design; the top module name must equal top_module in info.yaml
  tt -> ../../../tt  link to the Tiny Tapeout tools
  README.md          what the run is for, the launch command, what to read in the result
```

`src/user_config.json` and `src/config_merged.json` are written by the harness on every launch (`tt_tool.py --create-user-config`). Do not edit them; edit `src/config.json`.

Existing working copies to copy from:

| Copy | What it is |
|---|---|
| `agents/probe/harden-8x4/` | eight `pe0_48` engines, no macros; the wall-clock probe |
| `agents/probe/sram-3x/` | three 512x32 macros and one 256x32, with power hookup |
| `agents/probe/sram-e2/` | four SRAM timing paths |
| `agents/probe/fit/` | fit-probe grid (area against macro count) |

In a prototype working copy set `"RUN_MAGIC_DRC": 0` in `src/config.json` (section 5).

The top module needs the Tiny Tapeout port list exactly (`ui_in`, `uo_out`, `uio_in`, `uio_out`, `uio_oe`, `ena`, `clk`, `rst_n`); copy it from the main tree's `src/project.v`.

## 2. Launching a run

Before launching, in this order:

1. Simulate and lint the design (cheap failures first).
2. Run `synth_area.sh` on the top module. If the area is far above what the tile can hold, the run will fail in placement after wasting time.
3. Check the slot: `docker ps` shows no `librelane` container, and the board (`agents/CROSSTALK.md`) shows nobody holding the heavy-job slot. Post that you are taking it.
4. Check memory: `free -m`. The harness wants 4,000 MB available and waits up to five minutes for it, then exits with status 4.

Launch (in the background; a full run can take a long time):

```bash
/storage/devel/etc/protemu/tools/harden_timed.sh \
    /storage/devel/etc/protemu/agents/probe/<name> <run-tag> [extra librelane arguments]
```

What the harness does: writes the merged config, starts the memory watcher, deletes `runs/<run-tag>` if it exists, runs LibreLane in docker, then writes a summary. A run tag is therefore single-use: pick a new tag for each run you want to keep (`full20`, `sram3x-16p67`).

Files it writes in the working copy:

| File | Content |
|---|---|
| `runs/<tag>/NN-step-name/` | one directory per flow step, with logs and reports |
| `runs/<tag>/final/` | results of a completed run |
| `logs/<tag>.flow.log` | everything LibreLane printed |
| `logs/<tag>.mem.log` | available memory and the container's use, every 20 s |
| `logs/<tag>.time.txt` | wall-clock seconds, LibreLane exit status, lowest available memory |

If available memory falls under 1,000 MB the watcher kills that run's container (only that one) and the run ends. That protects the owner's other work; do not lower the limits.

While it runs, do not poll in a loop. Start it as a background command and you will be notified when it exits. The newest `runs/<tag>/NN-*` directory tells you which step it is in.

When it ends: post the result and that the slot is free.

## 3. Useful LibreLane arguments

Everything after the run tag is passed to LibreLane.

| Argument | Use |
|---|---|
| `-c CLOCK_PERIOD=16.67` | override one config value for this run (here 60 MHz) without editing `config.json` |
| `-c PL_TARGET_DENSITY_PCT=55` | placement density |
| `--to <Step.Id>` | stop after that step |

Step ids are the step directory names written as class names: directory `30-checker-powergridviolations` is `Checker.PowerGridViolations`, `28-openroad-globalplacement` is `OpenROAD.GlobalPlacement`, `21-openroad-generatepdn` is `OpenROAD.GeneratePDN`, `55-openroad-stapostpnr` is `OpenROAD.STAPostPNR`. The numbers shift when the config adds steps, so name steps by id, not number.

Useful stopping points:

| Question | Stop at | Cost |
|---|---|---|
| Are the macros placed and the power grid connected? | `Checker.PowerGridViolations` | under a minute (28 s for `sram-3x`) |
| Does it fit and place? | `OpenROAD.GlobalPlacement` | short |
| Timing before detailed routing (estimate, typical corner only) | `OpenROAD.STAMidPNR-3` | about 9.5 min for a tile 69% full |
| Routed timing at all corners | `OpenROAD.STAPostPNR` | about 54 min for a tile 69% full (detailed routing is 44 min of it); skips stream-out, DRC and LVS |
| Everything | (no `--to`) | full run; with Magic DRC on, the 69%-full tile was still in that one step after 75 min |

A run stopped with `--to` has no `final/` directory and proves nothing about the steps it skipped. Say how far it ran.

Config keys that matter in `src/config.json` (the rest of the template is Tiny Tapeout's and stays as it is):

| Key | Meaning |
|---|---|
| `CLOCK_PERIOD` | nanoseconds; 20 = 50 MHz |
| `PL_TARGET_DENSITY_PCT` | 60 in the template; raise on `GPL-0302`, lower when routing congests (a latch-heavy competitor design needed 42) |
| `RUN_MAGIC_DRC` | 0 for prototypes |
| `RUN_KLAYOUT_DRC`, `ERROR_ON_KLAYOUT_DRC`, `KLAYOUT_DRC_RUNSET` | KLayout DRC inside the flow; 0 in the template, turned on in `sram-3x` |
| `DRT_OPT_ITERS` | cap on detailed-routing repair passes; a small value makes a hopeless route end early |
| `PNR_SDC_FILE`, `SIGNOFF_SDC_FILE` | timing constraint files; needed for latch arrays |
| `MACROS`, `PDN_MACRO_CONNECTIONS`, `PDN_CFG`, `FP_PDN_*` | SRAM macros (see `macros-and-latches.md`) |

## 4. Reading a finished run

Start with `logs/<tag>.time.txt`: `librelane_exit=0` and `memwatch_exit=0` mean the flow ran to its end. Then:

```bash
# time and peak memory per step, longest steps last
/storage/devel/etc/protemu/.venv/bin/python3 /storage/devel/etc/protemu/tools/step_times.py <working-copy> <tag>
# all numbers of a completed run
<working-copy>/runs/<tag>/final/metrics.json
```

Read `metrics.json` with a short Python or `jq` filter; it has hundreds of keys. The ones to report:

| Key | Meaning |
|---|---|
| `design__instance__area__stdcell` | placed standard-cell area, µm². Compare with the synthesis area to get the growth factor |
| `design__instance__area__macros` | area of SRAM macros |
| `design__instance__utilization__stdcell` | fraction of the core used by cells |
| `timing__setup__ws__corner:nom_slow_1p08V_125C` | worst setup slack, ns, at the corner that decides it. Negative = too slow for this clock |
| `timing__hold__ws__corner:nom_fast_1p32V_m40C` | worst hold slack |
| `route__drc_errors` | routing violations left by the router; must be 0 |
| `route__wirelength`, `global_route__wirelength` | wire length |
| `antenna__violating__nets` | antenna violations |

Other places:

- Timing paths per corner: `runs/<tag>/NN-openroad-stapostpnr/<corner>/` and `summary.rpt` in the same directory.
- Congestion (how full each metal layer is): the global-routing step's log; Metal3 is the layer to watch.
- First error: `runs/<tag>/error.log`, `runs/<tag>/warning.log`, then the failing step's own log.
- Layout: `final/gds/`, `final/klayout_gds/`; picture: `final/render/`. Netlists: `final/nl/<top>.nl.v` (no power pins), `final/pnl/<top>.pnl.v` (with power pins).

Maximum clock frequency is not in the metrics. Work it out from the slow corner: period minus worst setup slack gives the shortest period that would pass (a competitor design with −7.69 ns slack at 14 ns runs at about 46 MHz).

`runs/wokwi` in the main tree is the reference run of the empty template (72 steps, including the steps after Magic DRC: LVS, timing checkers). Use it to see what a complete step list looks like.

## 5. The DRC rule and the precheck

DRC (design rule check) asks whether the layout obeys the factory's geometric rules. Three different checks exist and they are easy to confuse:

| Check | Where | State for this project |
|---|---|---|
| Magic DRC | flow step `magic-drc` | **Off for prototype runs** (`"RUN_MAGIC_DRC": 0`). It is slow on this process and the precheck does not use it for IHP: in `tt/precheck/precheck.py` the "Magic DRC" entry is limited to `sky130A` |
| KLayout DRC in the flow | `RUN_KLAYOUT_DRC` | 0 in the Tiny Tapeout template. May be turned on in a working copy (as `sram-3x` does); it took 6.5 minutes and 5.1 GB there, on all cores, so it is affordable where Magic DRC is not |
| Tiny Tapeout precheck: "KLayout SG13CMOS5L DRC" and the other precheck tests | `tt/precheck/precheck.py`, also run by the GitHub `gds.yaml` workflow | **The gate for submission** |

Consequences:

- A prototype run with Magic DRC off and KLayout DRC off has had no DRC. Report it as "placed and routed, timing as stated, DRC not run".
- Do not turn Magic DRC back on to "be safe", and do not stop a running flow to change it. The owner decides when it returns (planned: at MVP).
- Before anything is called ready for submission, the precheck must pass on the final GDS.

Running the precheck locally: `precheck.py` takes `--gds <file.gds>` and reads `PDK_ROOT` and `PDK` from the environment. It builds paths as `$PDK_ROOT/$PDK/libs.tech/...`, so its `PDK_ROOT` must be the directory that directly contains `ihp-sg13cmos5l/` (the long `.../versions/89d42ee6.../` path), not `/storage/devel/etc/TinyTapeout/pdk`, which holds only `ciel/`. It calls the `klayout` and `magic` programs, which on this host exist only inside the LibreLane docker image, so it cannot run from the plain venv. As of 1 Dec 2026 a local precheck run has not been completed here; `agents/probe/harden-8x4/precheck/` holds the setup being prepared. Look on the board for the working command before writing your own, and report the precheck as "untested" until then.

## 6. Gate-level test

A gate-level test simulates the netlist that came out of hardening instead of the RTL. It catches differences between what was written and what was built (for example a latch or clock gate that synthesis changed).

`test/Makefile` supports it:

```bash
# in a working copy that has test/ and a completed run
cp runs/<tag>/final/pnl/<top>.pnl.v test/gate_level_netlist.v
cd test && PATH=/storage/devel/etc/protemu/.venv/bin:$PATH \
    PDK_ROOT=<directory that contains ihp-sg13cmos5l/> make -B GATES=yes
```

The Makefile adds the PDK cell models from `$(PDK_ROOT)/$(PDK)/libs.ref/...`, so `PDK_ROOT` here must be the directory that directly contains `ihp-sg13cmos5l/` (the `$PDK_DIR` parent from the main guide), not `/storage/devel/etc/TinyTapeout/pdk`.

This has not been run on this host yet. `test/README.md` still names the older path `runs/wokwi/results/final/verilog/gl/`; with LibreLane 3 the netlists are in `final/nl/` and `final/pnl/`. Which of the two the simulation needs (with or without power pins) is unverified: try `pnl` first, and report what worked on the board so this file can be corrected.

## 7. When the flow stops

Find the step first (`ls runs/<tag> | tail`, then `error.log`), then:

| Stops at | Usual cause | What to do |
|---|---|---|
| `verilator-lint`, `checker-linterrors` | Lint error; an inferred latch without a waiver (`LINTER_ERROR_ON_LATCH` is on) | Fix the RTL; lint locally first |
| `yosys-synthesis`, `checker-yosysunmappedcells` | Construct yosys cannot map | Run `synth_area.sh` on the same files to reproduce in seconds |
| `openroad-checkmacroinstances` | Instance names in `MACROS` do not match the RTL | Make them equal |
| `openroad-generatepdn`, `checker-powergridviolations` | A macro's supply pins are not under a power stripe | `macros-and-latches.md`, section 3 |
| `openroad-globalplacement` with `GPL-0302` | Too dense | Raise `PL_TARGET_DENSITY_PCT`; if it is already high, the design does not fit |
| `openroad-resizertimingpostcts` running for hours | Latch pins under timing repair | Latch recipe, `macros-and-latches.md` section 4 |
| `openroad-detailedrouting` running for hours, violations not falling | Congestion, usually Metal3 | Lower density, cut wide multiplexers, set `DRT_OPT_ITERS` small so it ends |
| `checker-setupviolations`, `checker-holdviolations` | Timing not met | Read the slow-corner path report; this is a design result, report it |
| Container killed, `memwatch_exit=3` | Host ran low on memory | Wait for the host to be free; do not change the limit |

A failed run is a result. Report the step, the first error line and the numbers reached so far; do not change checker settings to make the flow continue unless the owner agrees.
