![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# GPIHost: a programmable protocol emulator for Tiny Tapeout

GPIHost is a Tiny Tapeout chip for the IHP SG13 CMOS5L process (8x4 tiles, 50 MHz). A host, such as a
microcontroller or an FPGA, loads programs over a 4-pin serial link. Two time-slice engines and a small fabric of
4-input lookup tables then drive and sample 20 protocol pins by themselves, so the host does not have to bit-bang the
protocol. No protocol is built into the silicon: a different program gives a different protocol.

**Status (21 Dec 2026).** The layout of the current sources routes, meets timing at 50 MHz at all three corners and
passes the Tiny Tapeout precheck run locally (10 of 10). Every chip test passes on the RTL and on the routed netlist.
No silicon exists. The RTL freezes on 31 Dec 2026; the figures on this page will then be replaced by those of the
final layout. <!-- FREEZE: replace with the final layout and the GitHub gds run of the final commit -->

**Read first:** the [datasheet](docs/info.md). <!-- FREEZE: "Read first" points to the write-up once it is committed -->

## At a glance

- **A protocol is a program.** An engine steps through numbered slots. Each slot drives up to four pins for a set
  number of clocks, can sample inputs, shift data and run a CRC or LFSR (checksum and pseudo-random shift
  registers), and picks the next slot from what it saw.
- **Two engines for two kinds of protocol.** E0 keeps 64 slots in an SRAM macro, for long programs. E2 keeps 32
  slots in latches, and one of its slots can last a single clock, for fast lines such as 10 Mbit/s Manchester.
- **Glue logic is loadable too.** A fabric of 4-input lookup tables, each with a flip-flop, takes bit-level coding
  and small state machines. In the tests it computes a CRC-8 over bits an engine sends.
- **Engines work without the host.** Each engine has a receive and a transmit FIFO, and the words one engine
  receives can be piped into another engine's transmit FIFO.
- **Checked from the pins in.** The chip tests touch only the Tiny Tapeout pins, so the same tests run on the RTL and
  on the routed netlist. Every protocol below runs on a Python model of the chip and on the RTL, which must agree on
  every pin on every clock. Deliberately broken copies of the RTL show that the tests can fail.

## What it runs today

Each row is a scenario in [`tools/verify/protocols/`](tools/verify/protocols/README.md): a program, the host frames
that load it, and the signals on the pins. The model and the RTL get the same frames and stimulus; a checker written
from the protocol's specification, which knows nothing of the chip, must accept the result.

| Protocol | Engine, clock | What it shows |
|---|---|---|
| UART, 9-bit multidrop, 115200 baud | E0, 50 MHz | A target that selects itself on its own address frame and passes data frames to the host only while selected |
| SPI target, mode 0, SCK 4 MHz | E0, 50 MHz | Answers each command byte from a 256-entry table in the SRAM, indexed by that byte |
| 1-Wire target | E0, 50 MHz | Reset recognised by its length, presence pulse, write and read slots on an open-drain pin |
| WS2812 LED chain | E0, 50 MHz | Keeps the first pixel and forwards the rest, re-timed |
| USB low speed, SE0 states | E0, 50 MHz | Tells end of packet, bus reset and suspend apart by their length |
| Manchester receive, 1 Mbit/s | E0, 50 MHz | Classifies each edge by the time since the last accepted edge |
| Manchester receive, 10 Mbit/s | E2, 40 and 60 MHz | One slot per clock on the latch engine |
| Manchester transmit, 10 Mbit/s (IEEE 802.3 coding) | E0, 40 and 60 MHz | A differential pair from the SRAM engine, words sent with no gap between them |
| MIL-STD-1553B receive, 1 Mbit/s | E0, 50 MHz | Sync found by its length, word type from its polarity, odd parity checked in the chip |
| UART in, SPI out | E0 and E2, 50 MHz | A bridge between two engines with no host action during the run (story below) |
| Three at once | E0, E2 and the fabric, 50 MHz | SPI target with table lookups, 10 Mbit/s Manchester receive, and a CRC-8 over the SPI reply bits in the fabric |

The 40 and 60 MHz rows are simulation clocks; the layout is timed at 50 MHz. More protocols, up to the full list of
the competition, are added here when their programs and scenarios are in the repository.
<!-- FREEZE: the acceptance list (UART, SPI modes 0-3, I2C 100/400 kHz, USB LS, 10 Mbit Ethernet RX/TX, JTAG, SWD, PS/2, CAN) -->

## One run, start to end

Six 9-bit UART frames arrive at 115200 baud on `ui_in[0]`. E0 runs a UART receiver program and turns each frame into
a word. One configuration setting pipes every word E0 receives into E2's transmit FIFO. E2 runs an SPI controller
program and sends each word as one 32-bit mode-0 transfer on `uo_out[1]` (clock), `uo_out[2]` (data) and `uio[1]`
(chip select).

After the frame that starts the engines, the host writes nothing. A UART checker decodes the input pin, an SPI
checker decodes the output pins, and the words must be the same. E0's own receive FIFO overflows after 4 words, as it
must: nobody reads it.

Load other programs into the same silicon and it is a 1-Wire device, a WS2812 repeater or a 1553 receiver. Nothing in
the chip knows any of these protocols. <!-- FREEZE: pick the final story, ideally a protocol nobody designed in -->

## Where to find what

| Question | Where |
|---|---|
| What is it, and how do I drive it? | [Datasheet](docs/info.md): pins, host link, address map, host rules, a first test |
| Why is it built this way? | [Architecture](docs/architecture.md) |
| Could I write a new protocol for it? | [Write a protocol](docs/programming.md); the toolchain reference manual in [`docs/gpihost-tools/`](docs/gpihost-tools/) (PDF) |
| How do you know it works, and what is not verified? | **[How GPIHost was verified](docs/verification.md)**; the [suites](tools/verify/README.md), [chip tests](test/README.md), the sign-off status below |
| How was AI used? | [Section 17 of the verification page](docs/verification.md#17-how-ai-was-used), with a dated log |
| Where is the RTL? | [`src/`](src/); `info.yaml` lists its files |
| How was the layout made and checked? | [Layout and precheck tools](tools/README.md) |

<!-- FREEZE: add the protocol list and the limits page when they are committed -->

## Sign-off status

From the local layout run of 21 Dec 2026 (LibreLane 3.1.0.dev4, clock 20 ns). Corners: slow 1.08 V 125 C, typical
1.20 V 25 C, fast 1.32 V -40 C.

| Check | Result |
|---|---|
| Setup | Met at every corner. Smallest margin on a path that ends at a flip-flop: +2.237 ns (slow corner) |
| Hold | Met at every corner. Smallest margin: +0.175 ns (fast corner) |
| Routing design rules, layout against netlist (LVS), antenna | 0, 0, 0 |
| Tiny Tapeout precheck, run locally | 10 of 10, the KLayout SG13CMOS5L design-rule check included |
| Gate-level test of the routed netlist | 8 of 8 |
| Area | Placed cells 590,025 um2 plus the SRAM macro; 52.9 % of the tile |
| Reported, not repaired | 86 pins over the slew limit at the slow corner (10 typical, 2 fast); no pin over the capacitance limit |
| Not done | Simulation with back-annotated delays, Magic design-rule check, the precheck on the Tiny Tapeout servers, silicon |

The chip has thousands of latches, and the timing tool lets a path borrow time across an open latch, so its summary
shows a setup margin of 0.000 ns whatever the real margin is. The setup figure above comes from a query by path class
on the finished layout. The GitHub `gds` workflow runs on pushes to `main`; its run of the final commit will replace
this table. <!-- FREEZE: link the gds run and its commit -->

## Repository map

| Path | What it holds | Command |
|---|---|---|
| `src/` | The GPIHost RTL and its flow settings (`config.json`); `info.yaml` lists its files. The `gds` job hardens it | (GitHub action) |
| `test/` | cocotb tests of the whole chip through its pins: `test.py` (smoke test) and `test_paths.py` (seven path tests) | `cd test && make` |
| `tools/verify/shell/` | Test benches of the host link, configuration bridge, stream FIFOs and pin matrix | `bash tools/verify/shell/run_all.sh` |
| `tools/verify/blocks/` | Test benches of the engine blocks and the LUT fabric | `bash tools/verify/blocks/run_blocks.sh` |
| `tools/verify/top/` | Checks of the chip top: lint, stopped-clock power-on, the frame lists of the tests, planted faults | `tools/verify/top/run_top_checks.sh` |
| `tools/verify/protocols/` | Protocol scenarios replayed on the RTL and on the reference model | `tools/verify/protocols/run_all.sh` |
| `tools/gpihost/` | Python toolchain: engine assembler, LUT fabric mapper, frame packer, reference model | `pytest tools/gpihost` |
| `tools/precheck/`, `tools/yosys_presynth_check.py` | Tiny Tapeout precheck on a finished layout; the synthesis check that the layout flow runs first | see `tools/README.md` |
| `docs/` | Datasheet (`info.md`), architecture, programming guide, toolchain reference manual (`gpihost-tools/`) | `docs/gpihost-tools/build.sh` |

## How to run the tests

Chip tests, with Icarus Verilog and the Python packages in `test/requirements.txt` (cocotb):

```sh
cd test
make -B                   # RTL: power-on pad safety, program load over the host link, E0, E2, LUT fabric, pipe, path tests
GATES=yes make -B         # gate-level test of a hardened netlist (see test/README.md for the netlist and PDK_ROOT)
python -m cocotb_tools.check_results results.xml   # non-zero exit if a test failed
```

Verification suites, from the repository root. Those that simulate the SRAM macro read its models from the PDK:
set `PDK_ROOT` to the directory that contains `ihp-sg13cmos5l/` and `PDK=ihp-sg13cmos5l`.

```sh
pytest tools/gpihost                                     # toolchain and reference model
bash tools/verify/blocks/run_blocks.sh                   # engine blocks and LUT fabric
bash tools/verify/shell/run_all.sh                       # host link, bridge, FIFOs, pin matrix, planted faults
tools/verify/protocols/run_all.sh                        # protocol scenarios, model against RTL
tools/verify/top/run_top_checks.sh                       # chip top
```

Each suite prints one line per check and a final count, and exits non-zero on any failure. `tools/verify/README.md`
describes what each one proves, and the README in each suite directory its tools, run time and limits.

## About Tiny Tapeout

Tiny Tapeout is an educational project that makes it easier and cheaper to get digital and analog designs made on a
real chip. Learn more at https://tinytapeout.com.

## Licence and provenance

Apache-2.0, see [`LICENSE`](LICENSE). Parts that come from elsewhere keep their own headers:

- The project skeleton (GitHub workflows, `test/` harness) comes from the Tiny Tapeout IHP project template.
- `src/pdn_cfg.tcl` is LibreLane 3.1.0.dev4's stock power-grid script (Apache-2.0, its header kept) with our own section
  at the end that connects the SRAM macro.
- `test/models/RM_IHPSG13_1P_*.v` are copies of the SRAM simulation models of the IHP Open PDK (Apache-2.0).
