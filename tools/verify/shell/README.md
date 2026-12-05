# Chip-shell verification

What it proves: the four shell modules between the pins and the engines behave as documented.

- **Host link** (`gp_host_link`): the 4-pin frame protocol, its bit timing and sampling margin.
- **Configuration bridge** (`gp_cfg_bridge`, `gp_wdr_stage`): address decode, word staging, run control, and the soft-reset restart sequence.
- **Stream FIFOs** (`gp_stream_fifos`, `gp_fifo`): counts, overflow flags and pipe routing.
- **Pin matrix** (`gp_pinmat`): input and output selection, the glitch filter and open drain.

Every check reads the design only at its ports.

Command, from anywhere:

```bash
# README.md
PDK_ROOT=<pdk root> PDK=ihp-sg13cmos5l bash tools/verify/shell/run_all.sh          # full run, about 16 min
PDK_ROOT=<pdk root> PDK=ihp-sg13cmos5l bash tools/verify/shell/run_all.sh quick    # no margin sweep, no mutants
```

The script finds the repository root from its own location and reads the design from `rtl/`. It writes everything to `out/` beside itself, prints one line per check, then a table and the count line `run_all.sh: N passed, M failed`. It exits non-zero on any failure. `bash tools/verify/shell/run_mutants.sh [ID-REGEX]` runs the mutation check alone.

## Contents

| Section | What runs |
|---|---|
| 1. Base host link | `pytest test_host_model.py` (Python host model only). `tb_host_link.v` (white-box). Six co-simulations with exact load-clock counts against traces from `host_model.py`. A sampling-margin sweep at N = 1, 2, 3, 4, 8, 16, 32. |
| 2. Testbenches | `tb_wdr_stage`, `tb_cfg_bridge`, `tb_host_readback`, `tb_host_race`, `tb_shell_pm`, `tb_pinmat` and `tb_stream_fifos`, each at every value of its parameter (WDR_MODE, FAST_PAD, FD). `tb_wdr_stage` also runs with the PDK cell model. |
| 3. Formal | `pinmat_od.sby`: k-induction proof that an open-drain pad never drives high and that 1- and 2-clock spikes never pass the filter (FAST_PAD 1 and 0), plus non-vacuity covers. |
| 4. Lint | `verilator --lint-only -Wall` per module and parameter value. A warning counts as a failure. |
| 5. Pre-synthesis check | The yosys sequence the hardening flow runs first (`read_verilog -DSYNTHESIS`, `hierarchy -check`, `proc`, `check`), once per shell top. Any reported problem counts as a failure. |
| 6. Mutants | `run_mutants.sh`: 92 one-line faults. Each is applied to a copy of an `rtl/` file and run against that module's testbenches. Every mutant must be killed. |

Helper files:

- `host_bfm.vh`: the host bus-functional model, written from the protocol description.
- `host_link_o8_wrap.v`: the adapter that lets the base host-link testbenches drive `gp_host_link`.
- `sg13cmos5l_dlygate4sd3_1.v`: a behavioural model of the delay cell.
- `pinmat_od_fv.v`: the formal harness.

## Tools

The script looks for these on `PATH`, and stops with a one-line message naming whatever is missing:

- `iverilog` and `vvp` (Icarus Verilog)
- `verilator`
- `python3` with `pytest`
- `yowasp-yosys` or `yosys`
- `yowasp-sby` or `sby`, with its smtbmc and witness tools and `z3`

It also needs:

- `PDK_ROOT` and `PDK`, for the `sg13cmos5l_stdcell` Verilog models and the typical liberty file. Either `$PDK_ROOT/$PDK` or a ciel tree under `$PDK_ROOT` works.
- `tools/run_verilog_testbench.sh`, the repository's simulation wrapper, which runs each testbench.

YoWASP yosys cannot read `/tmp`, so keep the repository outside `/tmp`. The script refuses to start with less than 1.5 GB of free memory.

## Time

About 16 minutes on the development host (measured: full run from a fresh copy, 53 checks), of which the mutation check takes
about 7 and `tb_host_race` about 6.

## Known limits

- The engines are stand-ins driven from the testbench. The real blocks' `busy` waveform is not simulated here.
- `tb_host_race` uses one random seed.
- The pre-synthesis check runs at default parameters only (not WDR_MODE 0, FD 2 or FAST_PAD 0).
- Synthesis area is not part of this suite.
- No gate-level simulation and no timing.
