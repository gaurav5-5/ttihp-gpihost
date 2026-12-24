# Chip-shell verification

What it proves: the four shell modules between the pins and the engines behave as documented.

- **Host link** (`gp_host_link`): the 4-pin frame protocol, its bit timing and sampling margin, and what the chip does when `HOST_FRM_N` goes high inside a frame or too soon after one (see "Host rules on HOST_FRM_N" below).
- **Configuration bridge** (`gp_cfg_bridge`, `gp_wdr_stage`): address decode, word staging, run control, and the soft-reset restart sequence.
- **Stream FIFOs** (`gp_stream_fifos`, `gp_fifo`): counts, overflow flags and pipe routing.
- **Pin matrix** (`gp_pinmat`): input and output selection, the glitch filter and open drain.

The checks read the design at its ports, with two exceptions: `tb_host_link.v` also reads the link's state and response byte, and the formal properties sit inside `src/gp_pinmat.v`.

Command, from anywhere:

```bash
# README.md
PDK_ROOT=<pdk root> PDK=ihp-sg13cmos5l bash tools/verify/shell/run_all.sh          # full run, 100 minutes to 2 hours
PDK_ROOT=<pdk root> PDK=ihp-sg13cmos5l bash tools/verify/shell/run_all.sh quick    # no margin sweep, no mutants
```

The script finds the repository root from its own location and reads the design from `src/`. It writes everything to `out/` beside itself, prints one line per check, then a table and the count line `run_all.sh: N passed, M failed`. It exits non-zero on any failure. `bash tools/verify/shell/run_mutants.sh [ID-REGEX]` runs the mutation check alone.

## Contents

| Section | What runs |
|---|---|
| 1. Base host link | `pytest test_host_model.py` (Python host model only). `tb_host_link.v` (white-box). Six co-simulations with exact load-clock counts against traces from `host_model.py`. A sampling-margin sweep at N = 1, 2, 3, 4, 8, 16, 32. |
| 2. Testbenches | `tb_wdr_stage`, `tb_cfg_bridge`, `tb_host_readback`, `tb_host_race`, `tb_shell_pm`, `tb_pinmat`, `tb_stream_fifos`, `tb_host_abandon` and `tb_host_glitch`, each at every value of its parameter (WDR_MODE, FAST_PAD, FD). `tb_wdr_stage` also runs with the PDK cell model. |
| 3. Formal | `pinmat_od.sby`: k-induction proof that an open-drain pad never drives high and that 1- and 2-clock spikes never pass the filter (FAST_PAD 1 and 0), plus non-vacuity covers. |
| 4. Lint | `verilator --lint-only -Wall` per module and parameter value. A warning counts as a failure. |
| 5. Pre-synthesis check | The yosys sequence the hardening flow runs first (`read_verilog -DSYNTHESIS`, `hierarchy -check`, `proc`, `check`), once per shell top. Any reported problem counts as a failure. |
| 6. Mutants | `run_mutants.sh`: 152 one-line faults. Each is applied to a copy of an `src/` file and run against that module's testbenches. Every mutant must be killed. |

## Host rules on HOST_FRM_N

`tb_host_abandon` and `tb_host_glitch` check these rules at the pins of `gp_host_link`. N is the clocks per bit (register 0x00) and H = max(N, 4) clocks.

1. A frame start is taken only if `HOST_FRM_N` was high for at least H clocks before it falls. The same after a reset: keep `HOST_FRM_N` high for at least 4 clocks after `rst_n` rises (H at the reset divider 4) before the first frame, and never hold it low across the release of reset (no frame starts then, until `HOST_FRM_N` has been high and falls again). Measured: a first frame is taken if the pin was sampled high at 2 or more clock edges after the release and refused entirely at 1, so the 4 clocks leave 2 clocks of margin.
2. A frame that starts too early is ignored entirely, until `HOST_FRM_N` next falls after H clocks high. A frame start during an answer is ignored too.
3. At the normal end of a frame `HOST_FRM_N` stays low until the last bit has been presented for floor(N/2) + 1 clocks. Measured earliest rise, in clocks into the last bit: N = 1: 1, N = 2: 2, N = 3: 2, N = 4: 3, N = 5: 3, N = 8: 5, N = 16: 9. An earlier rise drops the last byte: no answer.
4. After a glitch or an abandoned frame the host holds `HOST_FRM_N` high for at least H clocks. After a normal frame nothing is needed, because the answer lasts 10 bit periods.
5. `HOST_FRM_N` high for fewer than H clocks inside a frame abandons it: no answer, no completion IRQ, and the rest of the host's bits are ignored. Bytes accepted before stay committed (a BLOCK_LOAD writes each word as it arrives).
6. A low pulse on an idle `HOST_FRM_N`, or a frame cut before its first data bit, gets no answer. `HOST_FRM_N` held low with `HOST_DIN` at 0 still decodes as opcode 0x00 and answers `F0`.

Helper files:

- `host_bfm.vh`: the host bus-functional model, written from the protocol description.
- `host_link_o8_wrap.v`: the adapter that lets the base host-link testbenches drive `gp_host_link`.
- `sg13cmos5l_dlygate4sd3_1.v`: a behavioural model of the delay cell.
- `pinmat_od_fv.v`: the formal harness (the open-drain and spike-filter assertions and covers sit in `src/gp_pinmat.v` under `ifdef FORMAL`, because the filter-enable word is a latch word inside the block).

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

About 100 minutes on the development host (measured once, on a host shared with other jobs, full run from a fresh copy, 55 checks), of which the mutation check takes
about 69, `tb_host_abandon` about 17, `tb_host_race` about 7 and `tb_host_glitch` about 4. `quick` skips the mutants and the margin sweep
but still runs the two FRM_N testbenches.

## Known limits

- `HOST_FRM_N` high for H clocks or more inside a frame abandons it and starts a new frame at its end, so the rest of the host's bits are read as a new frame at an arbitrary alignment. Not closed by the link, and the tests only measure it.
- The engines are stand-ins driven from the testbench. The real blocks' `busy` waveform is not simulated here.
- `tb_host_race` uses one random seed.
- The pre-synthesis check runs at default parameters only (not WDR_MODE 0, FD 2 or FAST_PAD 0).
- Synthesis area is not part of this suite.
- No gate-level simulation and no timing.
