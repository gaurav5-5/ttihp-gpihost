# Sample testbench for a Tiny Tapeout project

This is a sample testbench for a Tiny Tapeout project. It uses [cocotb](https://docs.cocotb.org/en/stable/) to drive the DUT and check the outputs.
See below to get started or for more information, check the [website](https://tinytapeout.com/hdl/testing/).

## Setting up

1. Edit [Makefile](Makefile) and modify `PROJECT_SOURCES` to point to your Verilog files.
2. Edit [tb.v](tb.v) and replace `tt_um_example` with your module name.

## How to run

To run the RTL simulation:

```sh
make -B
```

To run gatelevel simulation, first harden your project and copy `../runs/wokwi/results/final/verilog/gl/{your_module_name}.v` to `gate_level_netlist.v`.

Then run:

```sh
make -B GATES=yes
```

If you wish to save the waveform in VCD format instead of FST format, edit tb.v to use `$dumpfile("tb.vcd");` and then run:

```sh
make -B FST=
```

This will generate `tb.vcd` instead of `tb.fst`.

## How to view the waveform file

Using GTKWave

```sh
gtkwave tb.fst tb.gtkw
```

Using Surfer

```sh
surfer tb.fst
```

## What the tests of the GPIHost chip check

`make -B` runs two cocotb modules (see `COCOTB_TEST_MODULES` in the Makefile). Both drive the chip only through the
Tiny Tapeout pins and use the host link driver of `hostlib.py`.

| Module | What it checks |
|---|---|
| `test.py` | Smoke test: power-on pad safety, program load over the host link, E2 toggling a pin, the LUT block passing a signal, E0 as a UART transmitter. Its frame lists are `smoke.trace` and `smoke_e0.trace`. Stage 6 reads signals inside the design and is skipped at gate level |
| `test_paths.py` | Path tests: one test case per scenario file `paths_<name>.trace` (`events`, `peers`, `pads`, `reset`, `drive`, `lookup`). Each scenario loads a small program, runs it and checks the host status words, the FIFO counts, the pins and the LUT block outputs against values of the cycle model `tools/gpihost/gpmodel.py`. It looks at wires of the chip top that the smoke test does not use: status reads of the pins and the RX shift registers, the input-only pins, the place of the absent engine E1, the peer inputs, the event nets of the LUT block, the soft reset of each block, the hard reset and the clear sweep. No signal inside the design is read, so it runs on the RTL and on the gate-level netlist |

The trace files are written, not typed: `tools/verify/top/make_path_traces.py test` rewrites all `paths_*.trace` (and
`tools/verify/top/make_smoke_trace.py` the smoke traces), and `tools/verify/top/run_top_checks.sh` fails if a file in
this directory is not what the generator writes. The file format is in the docstring of `hostlib.py`.
