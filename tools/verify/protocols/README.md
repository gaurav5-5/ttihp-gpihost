# Protocol scenarios: chip model and RTL against protocol checkers

This suite runs real protocol programs on the GPIHost engines and proves three things for each one:

1. The Python chip model (`tools/gpihost/gpmodel.py`) produces pin waveforms and host FIFO words that an independent
   protocol checker accepts.
2. The RTL of the chip blocks in `src/` does the same, from the same configuration frames and the same stimulus.
3. The model and the RTL agree clock by clock on every pad output and on every RX FIFO word.

It also proves that the checks can fail (a self-test feeds them empty and corrupted runs), and that three pieces of
LUT glue logic fit the bx_block fabric on both the K=16 and the K=8 architecture.

## Run it

`run_all.sh` (from the repository root, with the repository venv active)
```bash
PDK_ROOT=<your PDK root> PDK=ihp-sg13cmos5l tools/verify/protocols/run_all.sh
```

It prints one line per check and a final `TOTAL: <n> PASS, <m> FAIL (<s> s)` line, and exits non-zero on any failure.
The full log goes to `out/run_all.log`. One scenario alone: `python3 tools/verify/protocols/gen_vectors.py <name>`
(add `--no-rtl` to run only the chip model).

- **Tools on `PATH`:** `python3` (the repository venv; the suite uses only the standard library and `tools/gpihost`),
  `iverilog` and `vvp` (Icarus Verilog, `-g2012`), and `yowasp-yosys` or `yosys` (for the bx_block mapping).
- **Environment:** `PDK_ROOT` and `PDK`. The RTL run reads the SRAM macro simulation models from
  `$PDK_ROOT/$PDK/libs.ref/sg13cmos5l_sram/verilog/`. The script stops with a one-line message if anything is missing.
- **Time:** about 5 minutes on one core (285 s for the whole suite). Most of it is the long 1-Wire and USB runs (146 000 and 164 000 clocks).

## What runs

| Scenario | Engine and clock | What the chip does | Checked by |
|---|---|---|---|
| `uart9_multidrop` | E0, 50 MHz | 9-bit multidrop UART target, 115200 baud: an address frame with its own address selects it, any other address deselects it, and data frames reach the host only while it is selected | `models/uart.py` decodes the stimulus; the expected pushes follow the multidrop rule |
| `spi_target_lookup` | E0, 50 MHz | SPI target, mode 0, late chip select, SCK 4 MHz: a status byte, then a reply byte taken from a 256-entry table in the SRAM macro, indexed by the command byte | `models/spi.py` |
| `onewire_target` | E0, 50 MHz | 1-Wire target: reset recognised by its length, presence pulse, 8 write slots (command pushed to the host), 8 read slots (a byte from the host) on an open-drain pad | `models/onewire.py` |
| `ws2812_forward` | E0, 50 MHz | WS2812: keeps the first pixel, forwards the rest re-timed on DO | `models/ws2812.py` on both DIN and DO |
| `usb_ls_se0` | E0, 50 MHz | USB low-speed SE0 by its length: EOP or keep-alive, bus reset, suspend after 3 ms without activity | its own decoder in `scenlib/golden.py`, written from the USB 2.0 numbers |
| `manchester_rx_1m` | E0, 50 MHz | Manchester receive at 1 Mbit/s, each edge classified by the time since the last accepted edge | `models/manchester.py` |
| `manchester_rx_10m_e2_40mhz` | E2, 40 MHz | Manchester receive at 10 Mbit/s on the latch-slot engine (one slot per clock) | `models/manchester.py` |
| `manchester_rx_10m_e2_60mhz` | E2, 60 MHz | the same program at 60 MHz | `models/manchester.py` |
| `concurrent` | E0, E2, bx_block, 50 MHz | the three blocks of the chip at the same time: the SPI target with table lookups on E0, 10 Mbit/s Manchester receive on E2 (its frame falls inside the first SPI frame), and a CRC-8 over the MISO bits in the bx_block | each part by its own checker; the CRC by a separate bitwise CRC-8 |
| `bridge_uart_to_spi` | E0, E2, 50 MHz | UART frames received by E0 go through `pipe_cfg` into the E2 TX FIFO and leave on SPI, with no host action during the run | `models/uart.py` on the input, `models/spi.py` on the output |
| `mil1553_rx` | E0, 50 MHz | MIL-STD-1553B word receive at 1 Mbit/s from the two receiver outputs of a bus transceiver: sync found by its length, word type from the sync polarity, 16 data bits, odd parity checked in the chip (a word with wrong parity is not pushed and pulses an error output); words with no gap and the 4 us minimum gap between messages | `models/mil1553.py` decodes the stimulus; the expected pushes and the two outputs follow from its word list |
| `manchester_tx_10m_e0_40mhz` | E0, 40 MHz | Manchester transmit at 10 Mbit/s (IEEE 802.3 coding) on a differential pair from an SRAM engine: a 64-bit burst the host wrote already coded (one TX bit per half bit time), sent with no gap between TX words, then the start-of-idle signal | `models/manchester.py` on TD+; both outputs against the ideal waveform on every clock |
| `manchester_tx_10m_e0_60mhz` | E0, 60 MHz | the same at 60 MHz (3 clocks per half bit time; its own program file) | as above |

Then three more checks:

- `check-selftest` (`tests/test_checks.py`): for every scenario the checks must fail on an empty run, on a run with
  two bits of the first FIFO word flipped (where the scenario checks FIFO word contents), on a run without its FIFO
  words, and on a run with every chip-driven pad inverted; and they must pass on the vectors the run just wrote.
- `short-slots-model-rtl` (`tests/test_short_slots.py`): a UART transmitter on E0 whose reaction row leaves the idle
  slot in its first clock, with all slots 6, 7, 8, 9, 10 and 12 clocks long, with a 10-clock start slot among
  8-clock slots, and with a row window. With the short slots the start slot ends before the slot table has
  fetched its next slot, and the RTL runs a stale slot word (the assembler refuses these programs; the test lowers
  its limit to get them). Model and RTL must agree on every clock in all eight cases, and the RTL must send the
  right bytes exactly in the cases where the assembler's rule says it does.
- `lut-glue-mapping` (`lut/map_luts.py`): `lut/crc8_glue.v` (serial CRC-8), `lut/quad_dec.v` (quadrature decoder)
  and `lut/hs4_arb.v` (4-way token-ring arbiter) are mapped onto `tools/gpihost/arch/N16_K16.json` and
  `N16_K8.json` with `tools/gpihost/bxmap.py`, which also checks equivalence over 600 random clocks.

## Not yet written

These protocol scenarios are planned and do not exist yet: Modbus RTU target, I2C Fast-mode Plus target, I2C clock
stretching with timeout, I2C multi-controller arbitration, 1-Wire ROM search, CAN bit resynchronisation, USB
low-speed receive, USB bus turnaround, 10BASE-T link pulses, LIN auto-baud.

## Where things are

- `programs/`: the engine programs (`.pdl`, assembled by `tools/gpihost/gpasm.py`) and the lookup table
  `spi_reply.hex`.
- `scenlib/`: the scenario definitions (`scenarios.py`), the stimulus and host frames (`scenario.py`), the model and
  RTL runs (`run.py`), the protocol checks (`golden.py`) and the vector writer (`vectors.py`).
- `models/`: the protocol reference checkers (UART, SPI, Manchester, WS2812, 1-Wire, MIL-STD-1553B). They know nothing of the chip.
- `tb/`: test-bench files only. `core_harness.v` wires the chip blocks of `src/` as the chip top does, but with a
  byte-level host port in place of the serial host link; `tb_core_harness.v` plays the frames and the stimulus and
  records the pads and the FIFO words; `sg13cmos5l_dlygate4sd3_1.v` is a zero-delay model of the one library delay
  cell that `src/gp_wdr_stage.v` instantiates.
- `out/` (made by the run, not kept in the repository): `out/vectors/<scenario>/` holds the frames, the per-clock
  pins (expected values from the RTL run), the FIFO words, the clock period, `meta.json` and a `README.txt` for a
  pin-level replay on the chip top; `out/sim/` holds the compiled RTL image and the simulation work files.

## Model and RTL: one known timing difference

(Slots that end before the slot-table prefetch is done are not a difference: the model holds the slot-table words
as the RTL does. See `short-slots-model-rtl` above.)

**Table lookup latency.** When an E0 program looks up a byte in the SRAM table (the `do=lookup` action), the
Python model puts the byte into the TX shift register in the same clock. The RTL puts it there 2 clocks after the
SRAM arbiter grants the read. So a program that drives the first reply bit soon after the lookup can get a stale bit
from the RTL, followed by the whole reply one bit late. `spi_target_lookup` runs SCK at 250 ns (12.5 clocks per SCK
period), and model and RTL agree there. To see the difference:

`probe_lookup_latency.py` (run from the repository root)
```bash
python3 tools/verify/protocols/tests/probe_lookup_latency.py 120
```

With SCK at 120 ns (the SCK fall comes 3 clocks after the lookup at the SCK rise) the first difference is at clock
208: MISO is 1 in the model (reply bit 7) and 0 in the RTL. The probe prints the differing clocks; it is not a
pass/fail check and is not part of `run_all.sh`. The RTL is the reference. Until the model is changed, leave at least 4 clocks between a lookup and the next data action
on E0 (a margin read from this run, not a measured bound). The 2-clock figure comes from reading
`src/ce_slotsram.v` and `src/ce_core.v`, not from a probe of internal nets. At SCK 80 ns the two agree; that case is
not explained.

**Row time windows** (model and RTL agree; a rule for program writers). With `pre=0` (one clock per slice) a row
with `window=e1e2` first fires on an edge `e1 + 2` clocks after the edge that restarted the slot, not `e1 + 1`: event
1 fires in the first clock of slice `e1` and the window bit is registered from it. `manchester_rx_10m_e2.pdl` uses
`e1=2` for "4 clocks or more" for that reason.

## Known limits

- `mil1553_rx` is a word receiver, not a remote terminal: it does not decode the command word, count data words or
  send a status word. Its stimulus is ideal apart from the 40 ns the receiver outputs are both low at each zero
  crossing; zero-crossing jitter and bit-rate error are not part of the scenario. `tests/probe_mil1553_margin.py`
  measures them on the chip model with random messages (not a pass/fail check, not part of `run_all.sh`): the
  receiver is right with every edge moved by up to 85 ns and wrong in most runs at 100 ns; it is right with
  100 ns of both outputs low even with the bit rate 4 % off; 200 ns of both outputs low is the limit (right at
  exactly 1 Mbit/s, wrong in half the runs with the bit rate 0.2 % off). The host must also read one word every
  20 us; the scenario reads through the harness port, not through the serial host link.
- `manchester_tx_10m_e0_*` sends 64 bits, the content of the 4-word TX FIFO at one TX bit per half bit time. A whole
  Ethernet frame is at least 576 bits with its preamble; the suite writes nothing during the run, so refilling the
  FIFO while a frame is sent is not shown. The 10 Mbit/s rate needs a clock that is a multiple of 20 MHz (40 or
  60 MHz); at 50 MHz a half bit time is 2.5 clocks. The 300 ns start-of-idle length is a value inside the 250 to
  450 ns the check accepts; that range was not read from the IEEE 802.3 text. Link pulses are not sent.

- The harness builds what the chip builds: one SRAM engine (E0), E2 and the bx_block. A scenario that gives a
  program to E1 is refused. `core_harness.v` has a parameter `N_SRAM`; with 2 it also builds E1, which no scenario
  uses and the chip does not have.
- The RTL run uses `tb/core_harness.v`, not the chip top `src/project.v`: the serial host link is not in the loop,
  and the top also clears the registered eng-bus pulse bits on a soft reset, which the harness does not. A pin-level
  replay of the vectors on the chip top is not part of this suite.
- `src/` holds the K=16 bx_block only, so the RTL runs use K=16. The K=8 fabric is covered only by the LUT glue
  mapping, not by an RTL replay.
- The model applies soft resets at once and reads busy as 0; the RTL sequences them. The harness waits for busy 0,
  so this cannot show in the pin comparison.
- Vector files for runs longer than 200 000 clocks are written gzip-compressed; no current scenario is that long,
  so that path is untested.
