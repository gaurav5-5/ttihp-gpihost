# Tests of the GPIHost chip

These tests drive the chip only through its Tiny Tapeout pins, the way a host on the demo board would. They use
[cocotb](https://docs.cocotb.org/en/stable/) (version in `requirements.txt`) and Icarus Verilog, and the host link
driver in `hostlib.py`. The same tests run on the RTL and on the gate-level netlist of a finished layout.

## How to run

RTL simulation, from this directory:

```sh
make -B
python -m cocotb_tools.check_results results.xml   # non-zero exit if a test failed
```

The SRAM macro and delay-cell models the RTL run needs are in `models/` (copies of the IHP PDK models, Apache-2.0,
headers kept). No PDK is needed.

Gate-level simulation of a finished layout:

1. Copy the netlist of the layout to this directory. After a local run of the Tiny Tapeout flow it is
   `../runs/<run-tag>/final/nl/tt_um_gaurav5_5_gpihost.nl.v`; the GitHub `gds` workflow copies it by itself.

   ```sh
   cp ../runs/<run-tag>/final/nl/tt_um_gaurav5_5_gpihost.nl.v gate_level_netlist.v
   ```

2. Set `PDK_ROOT` to the directory that contains `ihp-sg13cmos5l/` (the cell and SRAM models are read from it), then
   run:

   ```sh
   make -B GATES=yes
   ```

Icarus Verilog 12 does not simulate the PDK cell models (the flip-flops stay unknown); the gate-level runs of this
project used Icarus Verilog 14.0 (development build). The header of the `Makefile` explains how it chooses the design
and the test modules.

To save the waveform as VCD instead of FST, change `tb.v` to `$dumpfile("tb.vcd");` and run `make -B FST=`.

## How to view the waveform file

Using GTKWave

```sh
gtkwave tb.fst tb.gtkw
```

Using Surfer

```sh
surfer tb.fst
```

## What the tests check

`make -B` runs two cocotb modules (see `COCOTB_TEST_MODULES` in the Makefile). Both drive the chip only through the
Tiny Tapeout pins and use the host link driver of `hostlib.py`.

| Module | What it checks |
|---|---|
| `test.py` | Smoke test: power-on pad safety, program load over the host link, E2 toggling a pin, the LUT block passing a signal, E0 as a UART transmitter. Its frame lists are `smoke.trace` and `smoke_e0.trace`. Stage 6 reads signals inside the design and is skipped at gate level |
| `test_paths.py` | Path tests: one test case per scenario file `paths_<name>.trace` (`events`, `peers`, `pads`, `reset`, `drive`, `lookup`, `control`). Each scenario loads a small program, runs it and checks the host status words, the FIFO counts, the pins and the LUT block outputs against values of the cycle model `tools/gpihost/gpmodel.py`. It looks at wires of the chip top that the smoke test does not use: status reads of the pins and the RX shift registers, the input-only pins, the place of the absent engine E1, the peer inputs, the event nets of the LUT block, the soft reset of each block, the hard reset and the clear sweep. No signal inside the design is read, so it runs on the RTL and on the gate-level netlist |

The trace files are written, not typed: `tools/verify/top/make_path_traces.py test` rewrites all `paths_*.trace` (and
`tools/verify/top/make_smoke_trace.py` the smoke traces), and `tools/verify/top/run_top_checks.sh` fails if a file in
this directory is not what the generator writes. The file format is in the docstring of `hostlib.py`.

`test_placeholder.py` tests the Tiny Tapeout example design. It runs only when `src/` holds that design (see the
`Makefile` header).
