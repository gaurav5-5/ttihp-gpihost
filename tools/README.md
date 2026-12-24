# Tools

Reusable scripts. Each takes the working-copy path (a project root holding `info.yaml`, `src/` and `tt/`) as its first argument.

| Script | What it does | How to call |
| :--- | :--- | :--- |
| `harden_timed.sh` | Runs the Tiny Tapeout hardening flow (same LibreLane command line as `tt_tool.py --harden`) into `runs/<run-tag>`, with wall-clock timing and the memory watcher. Writes `logs/<run-tag>.{flow.log,mem.log,time.txt}`. Refuses to start under 4 GB of available memory. Extra arguments go to LibreLane. | `tools/harden_timed.sh <working-copy> <run-tag> [-c CLOCK_PERIOD=16.67] [--to OpenROAD.STAPostPNR]` |
| `memwatch.sh` | Logs available host memory, swap, and the memory and CPU of the LibreLane container that has the working copy mounted, one line per interval. Kills that container (only that one) if available memory drops below the minimum. Stops when `logs/.memwatch_stop` appears. Started by `harden_timed.sh`; can also run alone. | `tools/memwatch.sh <working-copy> <log-file> [interval-s] [min-available-MB]` |
| `step_times.py` | Prints wall-clock seconds and peak memory per flow step of a run directory, then the N longest steps, optionally next to a reference run. | `.venv/bin/python3 tools/step_times.py <working-copy> [run-tag] [--ref <run-dir>] [--top N]` |
| `timing/path_slack.sh` | Worst setup and hold slack of a finished layout run at three corners, split by the kind of cell a path ends at, plus hold through the write-data delay cells. The flow's own summary shows 0 for latch paths that borrow time, which hides the flip-flop paths. Only reads the run; takes about 2 minutes and needs docker and `PDK_ROOT`. | `PDK_ROOT=<pdk store> bash tools/timing/path_slack.sh <working-copy>/runs/<run-tag> [<out-dir>]` |
| `micropython/` | MicroPython package for the Tiny Tapeout demo board: loads packed programs into the chip and exchanges FIFO words with the engines. Tested on an emulated board only (`tools/verify/micropython/`). See its README. | copy `tools/micropython/examples/tt_um_gaurav5_5_gpihost` to `/examples` on the board |
| `run_verilog_testbench.sh` | Compiles and runs one self-checking Verilog testbench with Icarus Verilog and reads its result line (`RESULT: PASS` or `RESULT: FAIL`); exit 0 on pass, 1 on a failed or missing result line, 2 on a compile error. `iverilog` and `vvp` come from `PATH`, or from `IVERILOG` and `VVP`. The verification suites call it through the short script kept at its earlier path under `.claude/skills/protemu-sim/scripts/`. | `tools/run_verilog_testbench.sh [-g STD] [-D NAME[=VALUE]]... [-I DIR]... [-w FILE.vcd] [-l LOGFILE] <testbench.v> <source.v>...` |
| `yosys_presynth_check.py` | Reproduces in about a second the Yosys `check` that stops the flow at `Checker.YosysSynthChecks` ("N Yosys check errors found"): `read_verilog`, `hierarchy`, `proc`, `check` on the sources of `info.yaml`. Run it on a working copy before launching a hardening run: lint and area-only synthesis do not run this check (a loop variable shared by a clocked and a combinational block passes both and stops the flow). Needs `PDK_ROOT` and `yowasp-yosys` or `yosys`; do not run it from `/tmp` with YoWASP yosys. | `PDK_ROOT=<pdk-store> python3 tools/yosys_presynth_check.py <working-copy> [--keep]` |

## `precheck/`

The Tiny Tapeout precheck (`tt/precheck/precheck.py`, tech `ihp-sg13cmos5l`) needs `gdstk`, `numpy`, the command `yowasp-yosys` and the programs `klayout` and `magic`. The LibreLane image has the programs but not the three others. The scripts build a local image on top of the LibreLane image; nothing is installed on the host. Set `PDK_ROOT` to the PDK store before calling them.

```bash
# run the precheck on the final GDS of a finished run; the run and its working copy are only read
tools/precheck/run_precheck.sh <working-copy>/runs/<tag> [<out-dir>]      # <out-dir> default: runs/precheck/<tag>/
tools/precheck/run_precheck.sh <working-copy>/runs/<tag>/final/gds/<top>.gds [<out-dir>]   # same, given the GDS
PRECHECK_TIMEOUT_MIN=60 tools/precheck/run_precheck.sh <run-dir>           # time limit in minutes (default 45, 0 = none)
# the antenna gate: the precheck has no antenna check for this tech; this reads the run and prints the two numbers
tools/precheck/check_antenna.sh <working-copy>/runs/<tag>                  # exit 0 only when nets and pins are both 0
```

| File | What it is |
| :--- | :--- |
| `precheck/Dockerfile` | `FROM ghcr.io/librelane/librelane@sha256:af2405f5...cace2469` (the digest of the tag `3.1.0.dev4` on this host), plus into `/opt/precheck-site` (on `PYTHONPATH`; the Nix Python of the image is untouched): gdstk **0.9.56** (0.9.52 of `requirements.txt` has no Python 3.13 wheel; 0.9.56 is the first with one), numpy **2.3.5** (1.26.4 has none), and `click 8.3.1`, `platformdirs 4.9.4`, `wasmtime 42.0.0`, `yowasp-runtime 1.88`, `yowasp-yosys 0.63.0.0.post1107` (the versions of `requirements.txt`; PyPI packages are pinned by version, not by hash). The image has no `pip` module: the wheel that `ensurepip` carries is run directly. The gdstk wheel needs `libz.so.1` and `libstdc++.so.6`, which exist only in `/nix/store`: they are linked into `gdstk.libs/` (the RUNPATH of the module), `LD_LIBRARY_PATH` is not touched. Build: 43 s, `docker build -t protemu-precheck:3.1.0.dev4 tools/precheck/` (run_precheck.sh does it when the image is missing). |
| `precheck/run_precheck.sh` | Builds in `<out-dir>` the layout that `create_tt_submission` (tt/project.py) gives the precheck: `info.yaml` (copy of the working copy's), `submission/<top>.{gds,lef,v}` (copies of `final/gds`, `final/lef` and `final/nl/<top>.nl.v`; netlist type `nl` for ihp-sg13cmos5l), copies of `tt/precheck` and `tt/tech` (precheck.py writes `reports/` next to itself and reads `../tech/<tech>/def`); `precheck/reports/` of the copy is emptied first, so a stale result file cannot be taken for this run's. Runs `precheck.py --gds ... --tech ihp-sg13cmos5l` in a named container as uid 1000 with `PDK_ROOT` = the directory that directly contains `ihp-sg13cmos5l/`, `HOME=<out-dir>/home`, the PDK mounted read only, and the memory watcher on (kills only its own container under 1000 MB). Writes `results.md`, `results.xml` (one `<testcase>` per check), `precheck.log`, `mem.log`, `time.txt` (also: image id, sha256 of the script and the Dockerfile, peak container memory and CPU). Refuses an `<out-dir>` inside the run (exit 2, nothing created); the working copy may be the project root. |
| `precheck/check_antenna.sh` | Read-only. Prints `antenna__violating__nets`, `antenna__violating__pins` and the file they came from: `final/metrics.json`, cross-checked with the newest `*-openroad-checkantennas*/or_metrics_out.json` (it must be newer than the last detailed routing). Exit 0 both numbers 0; 1 not 0; 2 bad input, no data, the two sources disagree, or the check predates the routing. |

Exit status of `run_precheck.sh`:

| Exit | Meaning |
| :--- | :--- |
| 0 | every check passed |
| 1 | a check failed, or `precheck.py` stopped without a table (assertion, traceback); the message says which |
| 2 | bad arguments, missing input, refused output directory |
| 3 | image build failed |
| 4 | available memory under `MIN_START_MB` (4000) at the start |
| 5 | the time limit was reached; the script stopped its own container by its exact id |
| 125, 126, 127 | from `docker` itself (the command failed; not executable; not found in the image) |
| 130 | the script got INT or TERM and stopped its own container |
| 137 | the container was killed from outside (memwatch under 1000 MB host memory, the kernel OOM killer, or a `docker kill`) |

### What a pass means

"10 of 10" is **8 working checks and 2 that do nothing for a digital IHP design** (read in `tt/precheck/precheck.py` and in the precheck log):
- *KLayout pin label overlapping drawing*: its layer table is the sky130 one (`64/44`, `65/20`, `68/20` ... `76/20`); every row of its log is `EMP` on an IHP layout, and it ends with "0 total error(s)". It cannot fail on an IHP layout.
- *Analog pin check*: `is_analog = analog_pins > 0` and the function works only `if is_analog:`. With `analog_pins: 0` it returns at once.

Checks whose failure path was shown by running a deliberately broken layout: the KLayout SG13CMOS5L DRC (a 0.02 um Metal2 sliver gives "failed with 16 DRC violations") and the pin check ("Some ports are missing or have wrong dimensions"). The zero-area check was shown to fail only at function level. The other working checks have not been seen to fail here.

### Differences from the submission's own precheck

The submission's precheck runs on GitHub. The local image differs from it:

| Item | Local image | GitHub precheck |
| :--- | :--- | :--- |
| KLayout | 0.30.12 | 0.30.8 |
| gdstk | 0.9.56 | 0.9.52 |
| numpy | 2.3.5 | 1.26.4 |
| LibreLane (flow) | 3.1.0.dev4 | 3.1.0.dev8 |

None of these differences was shown harmless by running the GitHub environment locally. A local pass is evidence, not the verdict: the GitHub precheck is. Re-sync `tt/` and re-read its check list before sign-off.

### Cost

On two reference layouts with one SRAM macro (8x4 tiles), a run took 9 to 13 minutes and peaked at 3.6 to 3.8 GB of container memory. The KLayout deck is **not single-threaded**: `precheck.py` passes `thr=1`, but the deck reads `$threads` and defaults to the number of processors.

### Known limit: the DRC deck stalls on a layout with no Metal1res shape

With KLayout 0.30.12, the deck's connectivity setup does not end when GDS layer 8/29 (Metal1res) is empty: the log stops at `Starting IHP-SG13CMOS5L DRC connectivity setup` with KLayout at 100 % CPU. Layouts with the SRAM macro have shapes on that layer and take under a minute for the same step. One 1 um box on 8/29 in a copy of a stalling layout makes it finish. The time limit of `run_precheck.sh` (exit 5) stops such a run, and its message names this case. Whether KLayout 0.30.8 behaves the same is untested; the GitHub precheck has passed on a layout without a macro.

### The antenna gate

The precheck has no antenna check for this tech and the flow does not stop on antenna violations, so `check_antenna.sh` is the gate. `DRT_ANTENNA_REPAIR_ITERS` is the flow setting that matters: with the default of 3 repair rounds a reference layout kept one violating net; with 6 it was clean. The loop exits as soon as the layout is clean, so a cap of 10 costs nothing.

The PDK's own KLayout antenna deck (`run_drc.py --antenna_only`) reported no violation on the layout where the flow's check (OpenROAD) reports one net at 202.69 against a limit of 200.00. The two tools apply different rules; which one the foundry follows is not settled, so the deck is not part of the gate.
