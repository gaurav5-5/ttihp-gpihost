---
name: protemu-build
description: How to build, compile, simulate, lint, synthesise, harden, precheck and test the protemu (GPIHost) Tiny Tapeout chip project on IHP SG13 CMOS5L. Use this skill whenever you are about to run iverilog, verilator, yosys, cocotb, LibreLane, OpenROAD, KLayout or the Tiny Tapeout tools in /storage/devel/etc/protemu, whenever someone asks to build, compile, run the tests, get an area or timing number, harden a design, add an SRAM macro or a latch array, or check whether a layout passes, and before you report any area, timing or pass/fail result for this project. The tool paths, flow settings and host rules here are specific to this machine and project and are easy to get wrong from memory.
---

# Building and testing protemu

protemu is a chip design for one Tiny Tapeout 8x4 tile on the IHP SG13 CMOS5L process. "Building" it is not one command. There are four separate steps, each with its own tool, cost and kind of answer:

| Step | Tool | Takes | Answers |
|---|---|---|---|
| Simulate | Icarus Verilog, pytest, cocotb | seconds | Does the logic do the right thing? |
| Lint | Verilator | seconds | Will the flow accept this Verilog? |
| Synthesise | yosys (YoWASP) | seconds to minutes | How much cell area does it need? |
| Harden | LibreLane in docker | minutes to hours, gigabytes of memory | Does it place, route and meet timing? |

Run the cheapest step that answers the question. Most questions about area need only synthesis; only fit, routing and timing need hardening.

`BUILD_SK` below stands for `/storage/devel/etc/protemu/.claude/skills/protemu-build/scripts`. Use absolute paths; the working directory drifts between tool calls.

## Pick your task

| You want to | Go to |
|---|---|
| Run a testbench, a test suite, the models, or show a waveform | the `protemu-sim` skill (section 1 here is a pointer) |
| Check that Verilog is acceptable to the flow | section 2 |
| Get the area of a cell or block | section 3 |
| Run the project's cocotb test | section 4 |
| Place and route, get timing, congestion, a layout | section 5, then `references/hardening.md` |
| Use an SRAM macro or a latch array | `references/macros-and-latches.md` |
| Report a number or a pass/fail | section 6 |

## Fixed facts

These are specific to this machine. Do not probe `PATH` or guess; the full inventory is `/storage/devel/etc/protemu/agents/TOOLS.md`.

| Thing | Value |
|---|---|
| Project root | `/storage/devel/etc/protemu` |
| Python venv (everything Python) | `/storage/devel/etc/protemu/.venv` (never install into system Python) |
| Verilog simulator | `/usr/local/bin/iverilog`, `/usr/local/bin/vvp` (version flag is `-V`) |
| Lint | `/usr/bin/verilator` 5.032 |
| Synthesis | `/storage/devel/etc/protemu/.venv/bin/yowasp-yosys` 0.55. There is no native `yosys` |
| Place and route | LibreLane 3.1.0.dev4, docker image `ghcr.io/librelane/librelane:3.1.0.dev4`. OpenROAD, Magic, netgen and the KLayout program exist only inside that image |
| `PDK_ROOT` | `/storage/devel/etc/TinyTapeout/pdk` |
| `PDK` | `ihp-sg13cmos5l` |
| PDK files (`$PDK_DIR`) | `/storage/devel/etc/TinyTapeout/pdk/ciel/ihp-sg13/versions/89d42ee6d2fd9b50b86a1aada6fee6673c3e6008/ihp-sg13cmos5l` |
| Cell library | `sg13cmos5l_stdcell`; typical liberty `$PDK_DIR/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib` |
| Timing corners | `nom_slow_1p08V_125C` (setup is decided here), `nom_typ_1p20V_25C`, `nom_fast_1p32V_m40C` (hold) |
| Tile | 8x4, top module `tt_um_gaurav5_5_gpihost`, core about 1.208 mm² |
| Routing | signals on Metal2 to Metal4; Metal3 is the only horizontal layer, so it fills first |
| Clock | 20 ns (50 MHz) in `src/config.json`; 16.67 ns (60 MHz) is the stretch target |

Directories you leave alone: `Debug/`, `Release/`, `build/` (generated output), another agent's directory under `agents/` (read and run, do not edit), `agents/claude-opus-k/sealed/` (a sealed test; design agents must not read it), and `tt/` (the Tiny Tapeout tools, a separate checkout).

The main tree's `src/` is the real project. Experiments go in a working copy under `agents/probe/<name>/` (see section 5), not in `src/`.

## 1. Simulate

Use the `protemu-sim` skill: it has the runner scripts (`sim.sh`, `run_suite.sh`), the text waveform tool and the format for showing results to the user. If you cannot load skills, read `/storage/devel/etc/protemu/.claude/skills/protemu-sim/SKILL.md`.

Simulate before every other step. A block that fails its testbench has no meaningful area or timing.

## 2. Lint

```bash
verilator --lint-only -Wall --top-module <top> <file.v>...
```

The hardening flow starts with this same linter (steps `01-verilator-lint` to `04-checker-lintwarnings`) and stops on errors, so a lint failure found here saves a wasted hardening start.

- Start every file with `` `default_nettype none `` so a misspelt signal is an error, not a silent one-bit wire.
- Fix warnings in the RTL. Use an inline waiver only for a construct you intend, as narrowly as possible, with the reason beside it:
  ```verilog
  /* verilator lint_off LATCH */   // intended: this always block is the storage latch
  always @* if (gclk) mem = wdata_q;
  /* verilator lint_on LATCH */
  ```
- Unused top-level pins: Tiny Tapeout tops tie them off with `wire _unused = &{ena, uio_in, 1'b0};`.
- The flow treats an inferred latch as an error (`LINTER_ERROR_ON_LATCH` is on). An unintended latch means a missing `else` or default; an intended one needs the waiver above and the recipe in `references/macros-and-latches.md`.

## 3. Synthesise for area

```bash
# area of one module; -o is where the .ys script and .log are kept
$BUILD_SK/synth_area.sh -o /storage/devel/etc/protemu/agents/<you>/synth step_timer /path/step_timer.v

# a parameter override, and a name for the output files
$BUILD_SK/synth_area.sh -n match_row24 -o <dir> -c "-set N 24" match_row /path/match_row.v

# several files, with a define (latch designs instantiate library cells under SYNTHESIS)
$BUILD_SK/synth_area.sh -o <dir> -D SYNTHESIS tt_um_latch_probe latch_words.v latch_table.v tt_um_latch_probe.v
```

Output:

```
top=step_timer name=step_timer
area_um2=7795.834200 cells=666 flops=34 latches=0 unmapped=0
```

The script exists because three things go wrong when the yosys script is written by hand:

1. **The generic synthesis must be yosys' own `synth -flatten`, before `dfflibmap`.** With `dfflibmap` on unprepared logic, flip-flops stay as internal yosys cells, have no area, and the number comes out far too small without any error. A shortened hand-written pass list (used in this script until 1 Dec 2026) gave valid-looking numbers but skipped yosys' shift and multiplexer optimisations: a variable part select `flat[idx*W +: W]` came out about ten times too large, which overstated one whole design by 20 % while leaving others within 2 %.
2. **Inferred latches need the PDK latch map** (`$PDK_DIR/libs.tech/librelane/sg13cmos5l_stdcell/latch_map.v`). The script applies it always; it changes nothing when there are no latches.
3. **YoWASP yosys cannot read `/tmp`.** It runs in a sandbox with its own `/tmp`, and reports `Can't open script file`. Sources and the output directory must be under the project. The script refuses `/tmp` paths.

`unmapped` must be 0; anything else means some logic was not turned into library cells and the area is invalid (exit status 1).

Then check that nothing was optimised away, which happens silently when an output is unconnected or an input is tied off. Count the register bits in the RTL (the widths of every `reg` assigned in a clocked `always` block) and compare with `flops`; for `lfsr_unit`, `reg [31:0] sr` gives 32 and the script reports `flops=32`. A lower count means part of the design is missing from the number. A count a few higher is normal when yosys recodes a state machine (the log says `Found FSM state register`); say so when you report it.

Reference values with the current script (re-measured 1 Dec 2026): `pin_slice` 620.52, `step_timer` 7,795.83, `match_row` N=24 524.25, `lfsr_unit` 6,736.91, `latch_words` 67,557.37 (2,048 latches), `tt_um_latch_probe` 96,864.50. Numbers posted on the board up to [114] came from the older pass list: for logic without variable part selects they differ by under 2.5 % (rule-table automaton 89,155 then, 87,091 now; pool core 82,481 then, 82,228 now); the time-slice core of [088] was overstated (152,982 then, 121,571 now; all five additions 171,647 then, 140,602 now). When you compare with an older number, re-run it or say which script it came from.

**What this number is.** Cell area at the typical corner, before placement: no wires, no clock tree, no buffers, no timing. Placed area is larger, and by more than one expects. Our one measurement so far (probe `harden-8x4`, eight `pe0_48` engines, 20 ns, 1 Dec 2026):

| Stage | Area, µm² | Against this script |
|---|---|---|
| This script (standalone yosys) | 534,097 | ×1.00 |
| The flow's own synthesis report | 684,584 | ×1.28 (includes 6,152 tie cells) |
| Placed and routed, without fill | 832,434 | ×1.56 |

Most of the growth is buffers: 19,537 of them, including a hold buffer on nearly every flip-flop. The fit-probe grid (`agents/probe/fit/`, `agents/probe/fit-c/`, 1 Dec 2026) adds: flow synthesis is ×1.12 to ×1.25 of this script's figure, placed cells ×1.21 to ×1.27 of the flow's figure, hold buffers alone 12 to 17 % of placed cell area. A competitor reports ×1.16 to ×1.31 from their flow's synthesis figure to placed. When you compare a number from this script with a budget, say which of the three stages the budget is in. **There is no single logic budget:** what fits depends on the kind of logic and on the macros. Measured to the global-routing estimate at density 55, macros in one row: match-row logic passes at 480,000 µm² (old-script figure) with three 512x32 macros; logic built on 64:1 selectors passes at 380,000 and fails at 430,000; two time-slice engines with one 256x32 macro pass at 403,000 with the tile 53 % full.

Always give the conditions with the number: "typical corner, cell area only, before placement" (section 6). The growth factor is for a whole placed design; do not multiply a single block by it and present the result as that block's size. If a rough placed figure helps the reader, label it an estimate and name the factor.

For reference: one flip-flop `sg13cmos5l_dfrbpq_1` is 48.99 µm², one latch `dlhq_1` 30.84 µm², one configuration bit held in a flip-flop with a load multiplexer 67.13 µm².

Do not use `synth -lut` output as area: that maps to FPGA lookup tables and is only for counting LUTs (see `agents/claude-sonnet-k/exp5/synth_lut4.sh`).

## 4. Project-level test (cocotb)

```bash
cd /storage/devel/etc/protemu/test && PATH=/storage/devel/etc/protemu/.venv/bin:$PATH make -B
```

This is the test the GitHub workflow `test.yaml` runs on the top module. Details and how to read the result are in the `protemu-sim` skill, section 4. Three files must agree whenever the source list changes: `info.yaml` (`source_files`, `top_module`), `test/Makefile` (`PROJECT_SOURCES`) and `test/tb.v` (the instantiated module name).

The GitHub workflows (`gds.yaml`, `test.yaml`, `docs.yaml`, `fpga.yaml`) run only after a push. Pushing is the owner's decision; ask first.

## 5. Harden (place, route, time)

Hardening turns Verilog into a layout. It is the only heavy step, and the host is shared with the owner's other work, so it has rules. Read `references/hardening.md` before your first run; the short form is:

```bash
# <working-copy> holds info.yaml, src/ and a tt link; output goes to <working-copy>/runs/<run-tag>
/storage/devel/etc/protemu/tools/harden_timed.sh /storage/devel/etc/protemu/agents/probe/<name> <run-tag>

# afterwards: time and peak memory per step
/storage/devel/etc/protemu/.venv/bin/python3 /storage/devel/etc/protemu/tools/step_times.py \
    /storage/devel/etc/protemu/agents/probe/<name> <run-tag>
```

The rules, and why:

- **One heavy job at a time on the host.** Two runs together exhaust memory and both die. Before launching, check the board (`agents/CROSSTALK.md`) and `docker ps` for a running LibreLane container; post that you are taking the slot, and post again when you release it.
- **Use the harness, not `tt_tool.py --harden` directly.** The harness runs the same LibreLane command, but refuses to start under 4 GB of available memory, logs memory during the run, kills only its own container if the host runs low, and gives every run its own tag so results are not overwritten.
- **Never harden in the main tree for an experiment.** Make a working copy under `agents/probe/<name>/`. `runs/wokwi` in the main tree is the reference run of the empty template.
- **Never stop a run someone else started.** If a setting should change, apply it to the next run.
- **Magic DRC is off for prototype runs** (`"RUN_MAGIC_DRC": 0` in the working copy's `src/config.json`) until the owner says the design has reached MVP. On this process Magic DRC is slow and is not the check that gates submission; the Tiny Tapeout precheck (KLayout SG13CMOS5L DRC) is. A prototype run therefore has **no** DRC result at all, and you must say so when you report it.
- Agents may launch hardening runs for this project without asking the owner, when the host has the memory. In other projects the owner runs the builds.

Run only as far as the question needs: `--to Checker.PowerGridViolations` answers "is the power grid connected" in about half a minute; a full run takes far longer. Extra arguments after the run tag go to LibreLane, for example `-c CLOCK_PERIOD=16.67`.

## 6. Report a result

A number without its conditions gets reused wrongly later, and the owner makes architecture decisions from these numbers. Every result you give, to the user or on the board, carries:

- **What was measured**: module, parameters, file path, and which copy of the RTL.
- **How**: the command or script, and the log path.
- **Conditions**: for area "typical corner, cell area, before placement"; for timing the corner and the clock period; for a hardening run how far it ran (`--to`) and which checks were off.
- **Status**: `[VERIFIED-LOCAL]` only for what you ran or read yourself in this session; otherwise "untested" plus the command that would test it. Passing synthesis is not passing timing. Passing a flow with DRC off is not passing DRC.

Example:

> `step_timer` with capture register: **7,795.83 µm²**, 666 cells, 34 flip-flops. Typical corner, cell area only, before placement. `synth_area.sh`, log `agents/<you>/synth/step_timer.log`. `[VERIFIED-LOCAL]`. Timing: untested (needs a hardening run).

If a test or a check fails, fix the design. Do not edit the test, its expected values, or a checker setting to get past it; if you think the check is wrong, show the evidence and ask.

Write for a reader with little chip-design background: verdict first, then a small table, and one plain sentence on what a term means the first time it appears.

Clean up: delete scratch scripts and files when done. Reusable scripts belong in `/storage/devel/etc/protemu/tools/` and get a line in `tools/README.md`; read that README first and extend an existing harness rather than adding a similar one.

## Things that go wrong

| Symptom | Cause | What to do |
|---|---|---|
| `yosys: command not found` | No native yosys | Use `.venv/bin/yowasp-yosys` or `synth_area.sh` |
| `Can't open script file` from yosys | Path under `/tmp` | Work under the project tree |
| Area far too small, flip-flops missing from the cell list | `dfflibmap` ran on logic that was not synthesised first | Use `synth_area.sh` |
| `unmapped` not 0 | Latches or memories not mapped, or a black box | For latches check the latch map ran; a `reg` array becomes flip-flops, large ones belong in SRAM |
| A `/storage/devel/etc/...` path "does not exist" | You are in a sandbox that cannot see sibling directories | Do not conclude it is missing; see the note at the top of `agents/TOOLS.md` |
| `harden_timed.sh` waits, then refuses | Under 4 GB available | Another job is running, or the owner's work needs the memory. Wait; do not lower the limit |
| Flow stops at lint | Verilator error | Section 2 |
| Global placement fails with `GPL-0302` | Design too dense for the target | Raise `PL_TARGET_DENSITY_PCT`, or the design does not fit |
| Hours in a resizer step with latches present | Timing repair working on latch pins | The latch recipe in `references/macros-and-latches.md` |
| Setup violations only at `nom_slow_1p08V_125C` | That corner decides setup | Report the slow-corner slack; typical-corner slack is not the answer |
| Result files missing in `runs/<tag>/final` | The run stopped early or used `--to` | Read the last numbered step directory and `logs/<tag>.flow.log` |
