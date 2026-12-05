![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# GPIHost: a programmable protocol emulator for Tiny Tapeout

GPIHost is a Tiny Tapeout chip for the IHP SG13 CMOS5L process (8x4 tiles, 50 MHz). A host, such as a
microcontroller or an FPGA, loads programs over a 4-pin serial link. Three time-slice engines and a small fabric of
4-input lookup tables then drive and sample 20 protocol pins by themselves, so the host does not have to bit-bang the
protocol. No protocol is built into the silicon: a different program gives a different protocol. The datasheet is
[docs/info.md](docs/info.md).

<!-- placeholder-note -->
**Status of this repository: the hardened design is a placeholder.** The layout built from this repository
(`src/project.v`, the `gds` job) is the Tiny Tapeout example design (`uo_out = ui_in + uio_in`), not GPIHost. The
GPIHost RTL is in `rtl/`, and the `test` job simulates it. The reason: the full chip does not route yet at this size.
Layout runs of both sizing points ran into routing overflow; the smaller one was at 68 % cell utilisation after hold
repair, while the only layout that has routed on this project was at 50 %. The `gl_test` job therefore checks the
placeholder, not GPIHost.
<!-- /placeholder-note -->

## Where things are

| Path | What it holds | Command |
|---|---|---|
| `src/` | The design the `gds` job hardens, with its `config.json`; `info.yaml` lists its files | (GitHub action) |
| `rtl/` | The GPIHost RTL while it is not the hardened design; `rtl/source_files.txt` lists its files | |
| `test/` | cocotb test: `test.py` for GPIHost, `test_placeholder.py` for the placeholder | `cd test && make` |
| `tools/verify/shell/` | Testbenches of the host link, configuration bridge, stream FIFOs and pin matrix | `tools/verify/shell/run_all.sh` |
| `tools/verify/blocks/` | Testbenches of the engine blocks and the LUT fabric | `tools/verify/blocks/run_blocks.sh` |
| `tools/verify/top/` | Checks of the chip top in `rtl/`: lint, stopped-clock power-on, a program loaded over the host link | `tools/verify/top/run_top_checks.sh` |
| `tools/verify/protocols/` | Protocol scenarios replayed on the RTL and on the reference model | `tools/verify/protocols/run_all.sh` |
| `tools/gpihost/` | Python toolchain: engine assembler, LUT fabric mapper, frame packer, reference model | `pytest tools/gpihost` |
| `tools/precheck/`, `tools/yosys_presynth_check.py` | Tiny Tapeout precheck on a finished layout; the synthesis check that the layout flow runs first | see `tools/README.md` |
| `docs/info.md` | Datasheet: pins, host link, register map, host rules, a first test, what has been verified | |
| `docs/gpihost-tools/` | Reference manual of the developer toolchain | `docs/gpihost-tools/build.sh` |

`tools/verify/README.md` describes each suite. Which design is hardened is decided by one file: when
`rtl/source_files.txt` exists, `src/` holds the placeholder and `rtl/` the GPIHost RTL (simulated only); when it does
not, `src/` holds GPIHost itself and `info.yaml` lists its files.

## How to run the test

Requirements: Icarus Verilog and the Python packages in `test/requirements.txt` (cocotb).

```sh
cd test
make                      # GPIHost at RTL: power-on pad safety, program load over the host link, E2, LUT fabric, pipe
make DESIGN=placeholder   # the placeholder at RTL (only while src/ holds it)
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
