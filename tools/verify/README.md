# tools/verify: verification suites of GPIHost

Each suite reads the design from `src/` only, writes its outputs to `out/` beside its entry script, prints one line per
check and a final count, and exits non-zero on any failure. Tools are found on `PATH`; a suite that needs the PDK reads
`PDK_ROOT` and `PDK` (default `ihp-sg13cmos5l`). Each directory has a `README.md` with its tools, run time and limits.

| Suite | What it proves | Command |
|---|---|---|
| `shell/` | Host link, configuration bridge, stream FIFOs and pin matrix each behave as specified in RTL simulation, including deliberately broken variants being caught and the open-drain rule of the pin matrix | `tools/verify/shell/run_all.sh` |
| `blocks/` | The engine blocks (time-slice core, SRAM and latch slot tables, lookup) and the LUT fabric behave as specified in RTL simulation | `tools/verify/blocks/run_blocks.sh` |
| `top/` | The chip top lints clean, elaborates with one SRAM macro and 116 hold-delay cells, the smoke frame lists of the cocotb test are what the toolchain writes, and the stopped-clock power-on test passes. `run_mutants_top.py` plants faults in the top and reports which of them these checks and the cocotb test catch | `tools/verify/top/run_top_checks.sh` |
| `protocols/` | Protocol scenarios (programs, host frames, pin stimulus) give the same results on the RTL and on the reference model in `tools/gpihost` | `tools/verify/protocols/run_all.sh` |
| `micropython/` | The MicroPython host of `tools/micropython/` loads programs and exchanges FIFO words with the RTL: real firmware on an emulated RP2040 at a 50 MHz chip clock, with planted faults caught | `tools/verify/micropython/run_emulated.sh` |

Related checks outside this directory:

| Where | What it proves | Command |
|---|---|---|
| `test/` | cocotb test of the whole chip through its pins: power-on pad safety, program load with every frame answered `0xA5`, E2, LUT fabric, pipe; also at gate level | `cd test && make` |
| `tools/gpihost/` | Assembler, LUT mapper, frame packer and reference model | `pytest tools/gpihost` |
| `tools/yosys_presynth_check.py` | The design passes the yosys check that stops the layout flow before synthesis | see `tools/README.md` |
| `tools/precheck/` | Tiny Tapeout precheck on the GDS of a finished layout | see `tools/README.md` |
