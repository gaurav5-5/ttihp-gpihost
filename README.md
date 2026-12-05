![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# GPIHost: a programmable protocol emulator for Tiny Tapeout

GPIHost is a Tiny Tapeout chip for the IHP SG13 CMOS5L process (8x4 tiles, 50 MHz). A host, such as a
microcontroller or an FPGA, loads programs over a 4-pin serial link. Three time-slice engines and a small fabric of
4-input lookup tables then drive and sample 20 protocol pins by themselves, so the host does not have to bit-bang the
protocol. No protocol is built into the silicon: a different program gives a different protocol. The datasheet is
[docs/info.md](docs/info.md).

**Status: no layout of this design exists yet.** The chip in `src/` does not route at this size: global routing ends
with overflow. The `gds`, `docs` and `test` workflows run on pushes to `main` only.

## Where things are

| Path | What it holds | Command |
|---|---|---|
| `src/` | The GPIHost RTL and its flow settings (`config.json`); `info.yaml` lists its files. The `gds` job hardens it | (GitHub action) |
| `test/` | cocotb test: `test.py` for GPIHost, `test_placeholder.py` for the placeholder | `cd test && make` |
| `tools/verify/shell/` | Testbenches of the host link, configuration bridge, stream FIFOs and pin matrix | `tools/verify/shell/run_all.sh` |
| `tools/verify/blocks/` | Testbenches of the engine blocks and the LUT fabric | `tools/verify/blocks/run_blocks.sh` |
| `tools/verify/top/` | Checks of the chip top in `src/`: lint, stopped-clock power-on, a program loaded over the host link | `tools/verify/top/run_top_checks.sh` |
| `tools/verify/protocols/` | Protocol scenarios replayed on the RTL and on the reference model | `tools/verify/protocols/run_all.sh` |
| `tools/gpihost/` | Python toolchain: engine assembler, LUT fabric mapper, frame packer, reference model | `pytest tools/gpihost` |
| `tools/precheck/`, `tools/yosys_presynth_check.py` | Tiny Tapeout precheck on a finished layout; the synthesis check that the layout flow runs first | see `tools/README.md` |
| `docs/info.md` | Datasheet: pins, host link, register map, host rules, a first test, what has been verified | |
| `docs/gpihost-tools/` | Reference manual of the developer toolchain | `docs/gpihost-tools/build.sh` |

`tools/verify/README.md` describes each suite.

## How to run the test

Requirements: Icarus Verilog and the Python packages in `test/requirements.txt` (cocotb).

```sh
cd test
make                      # GPIHost at RTL: power-on pad safety, program load over the host link, E2, LUT fabric, pipe
GATES=yes make            # gate-level test of the hardened netlist (copied to test/gate_level_netlist.v; needs PDK_ROOT)
python -m cocotb_tools.check_results results.xml   # non-zero exit if a test failed
```

## About Tiny Tapeout

Tiny Tapeout is an educational project that makes it easier and cheaper to get digital and analog designs made on a
real chip. Learn more at https://tinytapeout.com.

## Resources

- [FAQ](https://tinytapeout.com/faq/)
- [Digital design lessons](https://tinytapeout.com/digital_design/)
- [Learn how semiconductors work](https://tinytapeout.com/siliwiz/)
- [Join the community](https://tinytapeout.com/discord)
- [Build your design locally](https://www.tinytapeout.com/guides/local-hardening/)
