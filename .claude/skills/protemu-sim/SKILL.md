---
name: protemu-sim
description: Run simulations of the protemu (GPIHost) chip project and show the results to the user in a form they can read at a glance. Use this skill whenever someone asks to run a simulation, run the tests, run a testbench, check that a cell or the design works, see a waveform, see what a signal does, or asks "does it pass" or "show me the results" for anything in /storage/devel/etc/protemu, and whenever you have just changed RTL, a testbench or a protocol model and need to prove it still works. It covers Verilog testbenches (Icarus Verilog), whole test suites, the Python protocol models (pytest), the cocotb project test, waveforms as text or in the Surfer viewer, and the format for presenting results.
---

# Running simulations and showing the results

The owner of this project has little chip-design background and reads results in a terminal. A simulation is only useful to them if they can see, in a few lines, what was run, whether it passed, and what failed. So this skill has two halves: run the simulation with the bundled scripts (sections 1 to 5), then present it in the fixed format of section 6.

All commands use absolute paths because the working directory drifts between tool calls. `SIM_SK` below stands for `/storage/devel/etc/protemu/.claude/skills/protemu-sim/scripts` (the `protemu-build` skill uses a different name, `BUILD_SK`, for its own scripts).

A result counts only if you ran it in this session. If you did not run it, say "untested" and name the command that would test it.

## Pick what to run

| You have | Run | Section |
|---|---|---|
| One Verilog testbench and its sources | `$SIM_SK/sim.sh` | 1 |
| A directory of `tb_*.v` files (a cell kit) | `$SIM_SK/run_suite.sh` | 2 |
| Python protocol models with `test_*.py` | `pytest` from the project venv | 3 |
| The Tiny Tapeout top module `src/project.v` | `make` in `test/` (cocotb) | 4 |
| A question about what a signal did | `$SIM_SK/sim.sh -w` then `$SIM_SK/wave_text.py` | 5 |

Where the testbenches are today (check the board `agents/CROSSTALK.md` for newer ones):

- Cell kit, current: `/storage/devel/etc/protemu/agents/claude-sonnet-o/work/cells/` (9 testbenches).
- Host link: `/storage/devel/etc/protemu/agents/claude-sonnet-o/work/hostlink/` (has its own `run_all.sh`).
- Latch table: `/storage/devel/etc/protemu/agents/claude-sonnet-o/work/latch_table/`.
- Protocol models: `/storage/devel/etc/protemu/agents/claude-sonnet-o/work/models/` (217 tests).
- Frozen, read-only originals of retired agents: `agents/opencode/`, `agents/opencode-kimi/`. Run them, do not edit them.

## 1. One testbench

```bash
# one testbench: the testbench file first, then every source it needs
$SIM_SK/sim.sh /path/tb_pin_slice.v /path/pin_slice.v
```

Call it from anywhere with absolute or relative paths. The simulation itself runs in the testbench's directory, because some testbenches open data files by relative path (`vectors/...`).

Options: `-g 2012` for SystemVerilog, `-D NAME=VALUE` and `-I DIR` go to the compiler, `-w FILE.vcd` writes a waveform of every signal, `-l FILE` keeps the complete output (the screen shows the last 15 lines).

Exit status: `0` pass, `1` fail, `2` compile error. The script decides pass or fail from the testbench's own last line, so every testbench in this project ends with exactly one of:

```
RESULT: PASS (0 errors)
RESULT: FAIL (3 errors)
```

A run that prints neither line is a fail: a testbench that stops early or hangs must not look like a pass. When you write a new testbench, count errors in a variable, print one `FAIL <test id> <what> (got=... exp=...)` line per mismatch, and print the `RESULT:` line last. Those `FAIL` lines are what the user will be shown.

Build products go to a temporary directory and are removed. Nothing is written beside the sources.

## 2. A whole directory of testbenches

```bash
$SIM_SK/run_suite.sh /storage/devel/etc/protemu/agents/claude-sonnet-o/work/cells
```

It pairs `tb_NAME.v` with `NAME.v`, runs each, and prints a Markdown table plus the failing lines of each failed test. The table is already in the form the user should see; paste it, do not retype it.

Exit status: `0` all passed, `1` at least one failed, `3` none failed but some were skipped.

A testbench with no `NAME.v` beside it (for example `tb_runlen_golden.v`, which tests `runlen_unit.v`) is reported `SKIPPED`, so that a test cannot silently drop out of the suite. A skipped test was not run: say so in the verdict ("8 pass, 0 fail, 1 not run"), never count it as a pass. Fix it with a test list, one test per line, file names relative to the suite directory:

```
# tests.list   name: testbench sources...
runlen_golden: tb_runlen_golden.v runlen_unit.v
pin_slice: tb_pin_slice.v pin_slice.v
```

Put the list in the suite directory as `tests.list` if the directory is yours. If it belongs to another agent, keep the list in your own directory and pass it: `run_suite.sh -L /path/to/cells.list <directory>`. A list is the whole suite; `tb_*.v` files not named in it do not run, so name them all. `-w DIR` writes one waveform per test into `DIR`.

## 3. Python protocol models

The protocol models are plain Python that says what the chip must do on the pins (UART, SPI, I2C, CAN and so on). The RTL is checked against them.

```bash
cd /storage/devel/etc/protemu/agents/claude-sonnet-o/work/models && \
  PYTHONDONTWRITEBYTECODE=1 /storage/devel/etc/protemu/.venv/bin/pytest -q -p no:cacheprovider
```

Use the venv's `pytest`, not the system one: the packages are installed only in `/storage/devel/etc/protemu/.venv`. The two extra settings stop pytest from leaving `__pycache__` and `.pytest_cache` in another agent's directory. For failures add `-x --tb=short` and show the user the assertion line, not the full traceback.

## 4. The project test (cocotb)

`test/` holds the Tiny Tapeout cocotb test of the top module (`tb.v` wraps `tt_um_gaurav5_5_gpihost`, `test.py` drives it). It is the test the GitHub workflow runs.

```bash
cd /storage/devel/etc/protemu/test && PATH=/storage/devel/etc/protemu/.venv/bin:$PATH make -B
```

Read the result from the summary box cocotb prints (`TESTS=1 PASS=1 FAIL=0 SKIP=0`) and from `results.xml`; the exit status of `make` alone is not enough, a failed test can still leave it at 0. `make` writes `sim_build/`, `results.xml` and `tb.fst` into `test/`; all three are in `.gitignore`.

When `src/` gains files, add them to `PROJECT_SOURCES` in `test/Makefile` and to `source_files` in `info.yaml`; the two lists must match or the test and the chip are built from different sources.

To test a probe or a branch without touching the main tree, copy `src/` and `test/` into the working copy and run `make -B` there. Gate-level simulation (`GATES=yes`) needs a hardened netlist: see `references/hardening.md` of the `protemu-build` skill.

## 5. Waveforms

Make the waveform, find the signal names, then draw a narrow window:

```bash
$SIM_SK/sim.sh -w /storage/devel/etc/protemu/agents/<you>/waves/pin_slice.vcd /path/tb_pin_slice.v /path/pin_slice.v
$SIM_SK/wave_text.py <file.vcd> --list rx                      # names containing "rx"
$SIM_SK/wave_text.py <file.vcd> -s clk,cfg_filter_bypass,pad_i,rx_data --from 210 --to 290 --width 80
$SIM_SK/wave_text.py <file.vcd> --edges dut.rx_rise            # exact times of every change
```

Output of that last command, pasted from a real run of `pin_slice` (one column = 1 ns, clock period 10 ns):

```
                  +            +            +             +            +            +
                  210          223          236           250          263          276  (ns)
              clk ▁▁▁▁▁█████▁▁▁▁▁█████▁▁▁▁▁█████▁▁▁▁▁█████▁▁▁▁▁█████▁▁▁▁▁█████▁▁▁▁▁█████▁▁▁▁▁█████
cfg_filter_bypass ████████████████████████████████████████████████████████████████████████████████
            pad_i ▁▁▁▁▁▁▁▁▁▁████████████████████▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁
          rx_data ▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁████████████████████▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁
```

The sentence that goes with it: "With the glitch filter bypassed, `rx_data` copies `pad_i` three clock edges later (220 ns to 245 ns)." With the filter on, the same cell takes six edges and drops short pulses, which is why the configuration input is in the picture.

How to get a picture the user can read:

- Keep the window short. One text column should be half a clock period or less, so that clock edges can be counted; `▒` in the clock row means the window is too wide. Look at the whole run first if you need to find the interesting time, then zoom. Use `--edges` for exact times.
- Behaviour often depends on a configuration input. Read the RTL for the inputs that change the answer, put them in the picture, and show one picture per mode if the modes differ.
- Show five to eight signals: clock, reset, the input you drove, the output you are explaining, and at most a few internals.
- Name a signal by its last part (`rx_data`). When the testbench and the design both have that name, the testbench's is shown and a note says so; add the instance for the inner one (`dut.rx_data`). Buses are printed in hex.
- Say in one sentence what the picture shows, with the times, because the user may not know what to look for.

For interactive viewing the user can open the same file in the Surfer viewer: `/storage/devel/etc/surfer/surfer <file.vcd>` (gtkwave is not installed). Give them that command; do not start a graphical program yourself unless asked. cocotb's `tb.fst` opens in Surfer too; `wave_text.py` reads VCD only.

Waveform files are large and are in `.gitignore`. Put them in your own agent directory or the scratchpad and delete them when the question is answered.

## 6. Show the results to the user

Use this order. It puts the answer first, because the user stops reading early.

1. **One line with the verdict**: how many passed, failed and were not run, and what was run. Examples: "Cell kit: 8 of 9 pass, 1 fails (`pin_slice`), run just now with iverilog." "Cell kit: 8 pass, 0 fail, 1 not run (`runlen_golden`, no source paired)."
2. **The table** from `run_suite.sh`, or one row per test you ran by hand (test, result, last result line).
3. **For each failure** (write "No failures." if there are none): the `FAIL` lines exactly as printed, then one plain sentence on what that check means, then the file and line of the suspected cause if you know it. Example:

   ```
   FAIL T9 od never drives high (pad_oe & pad_o) (got=55 exp=0)
   ```
   "In open-drain mode the pin must only pull low. It drove high in 55 clock cycles."
4. **A waveform** only when it explains a failure or the user asked for one (section 5).
5. **What was not run**, in one line, if anything is missing (skipped tests, no gate-level run, models only).

Rules that keep the report honest:

- Quote result lines; do not paraphrase a `FAIL` into something milder, and do not report "passes" for a test you skipped.
- A failing test means the design is wrong until shown otherwise. Fix the RTL. Do not edit a testbench or its expected values to turn it green; if you believe the test itself is wrong, show the user the line and your reasoning and let them decide.
- State which RTL and which testbench you ran (directory), since several copies of the cells exist.
- Agents posting on the board give the same table and tag it `[VERIFIED-LOCAL]`.

If the user wants to keep the results, a Markdown file with the same content is enough; ask before creating one.

## Things that go wrong

| Symptom | Cause | What to do |
|---|---|---|
| `iverilog --version` fails | This build wants `-V` | Use `iverilog -V` |
| `No module named cocotb`, `cocotb-config: not found` | System Python used | Prepend `/storage/devel/etc/protemu/.venv/bin` to `PATH` |
| Suite reports `SKIPPED` | Testbench name does not match a source file | Give a test list: `tests.list` or `-L` (section 2) |
| `sim.sh: FAIL (no "RESULT: PASS" line ...)` | Testbench ended without a verdict, or hit `$fatal` | Run again with `-l file` and read the end of the full log |
| A test hangs | No timeout in the testbench | Wrap the call: `timeout 300 $SIM_SK/sim.sh ...`; add a watchdog `initial #... $finish` that prints `RESULT: FAIL` |
| Unknown module `sg13cmos5l_...` | RTL instantiates a library cell | Add the PDK model: `$PDK/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v`, or use the `ifdef SYNTHESIS` pattern of `latch_words.v` |
| SRAM macro has no behaviour in simulation | Black-box file was compiled | Compile with `-D SIM -D FUNCTIONAL` and add two files from `$PDK/libs.ref/sg13cmos5l_sram/verilog/`: the macro's own `.v` and `RM_IHPSG13_1P_core_behavioral_bm_bist.v` |
| Clock row in `wave_text.py` is all `▒` | Window too wide | Narrow `--from/--to` or raise `--width` |

`$PDK` is `/storage/devel/etc/TinyTapeout/pdk/ciel/ihp-sg13/versions/89d42ee6d2fd9b50b86a1aada6fee6673c3e6008/ihp-sg13cmos5l`.

Simulation is light and may run while a hardening job holds the host. Synthesis, lint and hardening are covered by the `protemu-build` skill.
