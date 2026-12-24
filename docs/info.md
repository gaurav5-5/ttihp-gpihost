<!---
Datasheet page for tt_um_gaurav5_5_gpihost (GPIHost). Rendered by the Tiny Tapeout docs tool.
-->

## How it works

**Status: the design is laid out; no silicon exists yet.** The layout of the
chip in `src/` routes, meets timing at all three corners and passes the Tiny
Tapeout precheck run locally. The section "What has been verified" lists what
was measured and what is still open.

GPIHost is a protocol emulator. A host (a microcontroller or FPGA) sends
programs to the chip over a 4-pin link. The chip then drives and samples 20
protocol pins by itself, on its own clock, so the host does not have to
bit-bang the protocol. Changing the protocol means loading a different program.
No protocol is built into the silicon.

Target: IHP SG13 CMOS5L, 8x4 tiles, clock 50 MHz (20 ns).

### What the chip contains

| Block | What it does |
|---|---|
| E0 | One time-slice engine, 64 slots. Its slot programs live in a 256x32 SRAM macro. |
| E2 | One time-slice engine, 32 slots. Slots live in latches, and one slot can last a single clock. |
| `bx_block` | A fabric of 4-input lookup tables (LUT4) with a flip-flop per cell, set up from the host. For glue logic, bit-level coding and small state machines. |
| Pin matrix | Connects 20 protocol pins to engine and fabric signals. Includes input filtering and open-drain output. |
| FIFOs | Four streaming FIFOs: one receive and one transmit FIFO per engine. The engines can also be wired to each other through them. |
| Host link | The 4-pin serial link and the configuration bridge that writes program words into the blocks. |

The address map has room for a second SRAM engine, E1. This chip does not
contain it (see "Address map").

A time-slice engine steps through numbered slots. Each slot has a duration and
a waveform on up to four pins. A slot can also sample inputs, shift data, run a
CRC or LFSR (checksum and pseudo-random shift registers) and choose the next
slot from what it saw.

### Block diagram

```text
 host (MCU / FPGA)
   |  ui[6] frame (active low)     ui[7] data in
   |  uo[6] data out               uo[7] irq
   v
 +------------------------------+
 | host link + config bridge    |  frames in, program words out
 +--+-------------+------+------+
    |             |      |  (configuration words, run control)
    v             v      v
  +----+        +----+ +--------------+
  | E0 |        | E2 | |  bx_block    |
  | 64 |        | 32 | |  LUT4 + FF   |
  |slot|        |slot| |  fabric      |
  +-+--+        +-+--+ +------+-------+
    |             |           |
    +- 256x32 SRAM|           |
    |             |           |
    v             v           v
  +----------------------------------+
  | 4 streaming FIFOs (RX/TX per     |   host reads RX, writes TX;
  | engine, engine-to-engine pipes)  |   engines can feed each other
  +----------------------------------+
    |             |           |
    v             v           v
  +----------------------------------+
  | pin matrix: 20 protocol pins     |
  +----------------------------------+
     uio[7:0]  = P0..P7    bidirectional
     ui[5:0]   = P8..P13   inputs
     uo[5:0]   = O8..O13   outputs
```

E0 uses the SRAM. E2 does not.

### Pins

| Pin | Name | Direction | Use |
|---|---|---|---|
| `ui_in[6]` | HOST_FRM_N | in | Frame strobe, active low |
| `ui_in[7]` | HOST_DIN | in | Host data, least significant bit first |
| `uo_out[6]` | HOST_DOUT | out | Answer data to the host |
| `uo_out[7]` | HOST_IRQ | out | One-clock pulse when a frame is done. It is also high while idle if an enabled FIFO or engine condition is pending (register 0x02, reset value 0). |
| `uio[7:0]` | P0..P7 | in/out | Protocol pins. After reset they are inputs. |
| `ui_in[5:0]` | P8..P13 | in | Protocol inputs |
| `uo_out[5:0]` | O8..O13 | out | Protocol outputs. They stay 0 until enabled. |

### Pin matrix details

- Every input passes a 2-flop synchroniser. An optional 3-sample filter
  rejects 1- and 2-clock glitches (filter bypass: word 0xE20, reset value =
  bypass on all 14 inputs).
- Each engine has 4 input selects. The input pool has 24 sources: the 14 pins,
  constant 0, constant 1, and the 8 fabric outputs.
- Each output pin has a source select (engine pins, fabric outputs, constant 0
  or 1) and, for P0..P7, an output-enable mode: 0 off (reset), 1 always on,
  2 follow the selected engine, 3 follow a fabric output. P0..P7 can also be
  open-drain (pulls low, releases on 1).
- Engine to pin latency is one clock in the default build.

### Host link

The link runs on the chip clock (the host supplies it). One bit takes N clocks.
N is register 0x00 and is 4 after reset, which is 12.5 Mbit/s at 50 MHz.
Bytes go out least significant bit first. Each answer byte occupies 10 bit
slots: a 0, the 8 data bits, a 0.

| Frame | Bytes sent by the host | Answer |
|---|---|---|
| REG_WRITE 0x01 | `01 addr data` for addr 0x00, 0x01. For addr >= 0x02: `01 addr data chk` | `A5` |
| REG_READ 0x02 | `02 addr` | the register value |
| BLOCK_LOAD 0x10 | `10 alo ahi llo lhi data[len] chi clo` | `A5` |
| BLOCK_READ 0x11 | `11 alo ahi llo lhi chi clo` | `data[len] chi clo A5` |
| anything else | | `F0` |

- `chk = ~(addr ^ data)` for REG_WRITE to addresses 0x02 and up. On a
  mismatch nothing is written and the answer is `3C`.
- Checksums are CRC-16/CCITT-FALSE: polynomial 0x1021, start value 0xFFFF, no
  bit reflection, no final xor, high byte first.
- BLOCK_LOAD CRC covers every byte of the frame from the opcode to the last
  data byte. A good frame answers `A5`, a bad CRC answers `3C`.
- BLOCK_READ: the header CRC covers `11 alo ahi llo lhi`. The data CRC in the
  answer covers the data bytes only.
- `alo ahi` is the byte address, `llo lhi` the length in bytes (both 16-bit,
  low byte first). A word is 32 bits, little endian, at word address
  byte address / 4.

### Address map

Word addresses (byte address = word address x 4). All blocks are write-only
from the host except the telemetry window.

| Word address | Block | Access |
|---|---|---|
| 0x000..0x3FF | E0 configuration | write |
| 0x400..0x7FF | E1 configuration: not built in this chip, leave unused | write |
| 0x800..0xBFF | E2 configuration | write |
| 0xC00..0xDFF | `bx_block` | write |
| 0xE00..0xE02 | pin matrix: input selects of E0, E1, E2 | write |
| 0xE10..0xE1D | pin matrix: output pads 0..13 | write |
| 0xE20 | input filter bypass, bits [13:0] | write |
| 0xE21 | soft reset [3:0], FIFO flush [10:8], RX pop [14:12], pipe config [21:16] | write |
| 0xE22 | run control [3:0] | write |
| 0xE30..0xE32 | TX FIFO push, E0 / E1 / E2 | write |
| 0xE40..0xE42 | RX FIFO head, E0 / E1 / E2 (does not pop) | read |
| 0xE50 | status word | read |
| 0xE51 | pins and fabric outputs | read |
| 0xE52..0xE54 | E0 / E1 / E2: fail, flag0, LFSR value | read |
| 0xE55..0xE57 | E0 / E1 / E2: live receive shift register | read |

Pin matrix output pad word (0xE10 + pad number): bits [4:0] output select,
for P0..P7 bits [6:5] output-enable mode and bit [7] open-drain; for O8..O13
bit [6] output enable. Output select values 0..3 are E0 pins, 4..7 E1 pins,
8..11 E2 pins. The first test below uses 8 (E2 pin 0).

E1 is not built in this chip. Its four pins (output select 4..7) are constant
0, and so are its output enables, its flags and its LFSR value. In every
list on this page that names E0 / E1 / E2, the E1 entry (input select 0xE01,
FIFO words 0xE31 and 0xE41, telemetry 0xE53 and 0xE56, bit 1 of run control,
soft reset and FIFO flush, the E1 byte of the status word) keeps its place so
that E2 and `bx_block` have the same addresses as in a chip with two SRAM
engines. Leave these unused.

### Registers (REG_WRITE / REG_READ)

| Address | Write | Read |
|---|---|---|
| 0x00 | bit period N (clamped to >= 1) | N |
| 0x01 | ignored | `{6'b0, crc_err, last_ok}`; the read clears crc_err and sets last_ok |
| 0x02 | interrupt mask | interrupt mask |
| 0x03 | run control `{bx, E2, E1, E0}` | run control |
| 0x04 | soft reset request, one bit per block | busy, one bit per block (also 1 during a restart) |
| 0x05 | RX pop, one bit per engine | `{2'b0, rx_nonempty[2:0], tx_full[2:0]}` |
| 0x06 | - | fabric outputs `bo[7:0]` |
| 0x07 | - | `{2'b0, tx_ovf[2:0], rx_ovf[2:0]}` |

### Status word 0xE50

One byte per engine, so no count crosses a byte.

| Bits | Field |
|---|---|
| 31:28 | run control `{bx, E2, E1, E0}` |
| 27:24 | busy, or in a restart sequence |
| 23, 22 | E2 rx_ovf, tx_ovf |
| 21:19, 18:16 | E2 RX count, TX count |
| 15, 14 | E1 rx_ovf, tx_ovf |
| 13:11, 10:8 | E1 RX count, TX count |
| 7, 6 | E0 rx_ovf, tx_ovf |
| 5:3, 2:0 | E0 RX count, TX count |

Overflow flags stay set until the FIFO is flushed. A FIFO holds up to 4
32-bit words (the design target; a 2-word fallback exists).

### Host rules

These come from the verified RTL and its tests.

1. Load a block only while it is stopped. A configuration write to a running
   block is dropped, and the frame still answers `A5`. Stop with REG_WRITE
   0x03 and read 0x03 back first.
2. Write all four bytes of a word in one BLOCK_LOAD, lowest address first. A
   lone byte 3 commits the old bytes 0..2. Bytes 0..2 alone commit nothing.
3. Change run control, soft reset and RX pop with REG_WRITE to 0x03, 0x04,
   0x05, not with BLOCK_LOAD to 0xE21 or 0xE22. A BLOCK_LOAD word acts
   before its CRC is checked.
4. Before the first run of a loaded block, write its bit to soft reset
   (0x04), then to run control (0x03).
5. Soft reset: a request for a block not already restarting is carried out. A
   request that arrives while that block's restart sequence runs is absorbed
   (no second reset). Poll REG_READ 0x04 until the block's bit is 0 before
   the next request to it.
6. After stopping the SRAM engine (E0) with REG_WRITE 0x03, wait for its
   busy bit to read 0 before setting run again.
7. Read an RX FIFO head only after a status read showed a word present. Read
   0xE50 (or REG 0x05) first, then read and pop at most as many words as it
   showed.
8. Telemetry words 0xE51..0xE57 are fetched a byte at a time and can change
   between bytes while an engine runs. Read them with the engine stopped, or
   read twice and accept the value only if both reads agree.
9. The 0xE50 counts are exact: each byte of 0xE50 is fetched in one clock.
10. A corrupted REG_WRITE address that turns into 0x00 is not caught by the
    check byte. It would set the bit period. If an answer stops decoding,
    assume N changed and reset.
11. HOST_IRQ gives one rising edge per frame, at completion.
12. If the pop word of 0xE21 is used, it also rewrites pipe config from word
    bits [21:16], so it must carry the current pipe config.
13. Keep HOST_FRM_N high for at least H = max(N, 4) clocks before a frame
    starts. A fall after a shorter high time is ignored, and so is the rest
    of that frame: no answer, no HOST_IRQ. Waiting for the answer of the
    previous frame already gives this. After reset, keep HOST_FRM_N high for
    at least 4 clocks after `rst_n` rises, and do not hold it low while reset
    is released.
14. End a frame by raising HOST_FRM_N only after the last bit has been on
    HOST_DIN for at least floor(N/2) + 1 clocks. If HOST_FRM_N rises earlier,
    the last byte is dropped with no answer and no HOST_IRQ; the bytes before
    it stay committed.


## How to test

### Tools that make the frames

The Python toolchain in `tools/gpihost/` turns readable programs into host
frames. Run it from `tools/` (or put `tools/` on `PYTHONPATH`).

| Command | What it does |
|---|---|
| `python -m gpihost.cli asm FILE -e N -o OUT` | Assemble an engine program (`.pdl`) for engine N (0, 1, 2) into word writes |
| `python -m gpihost.cli bxmap --top T --pins PINS -o OUT FILES...` | Map Verilog glue logic onto the LUT4 fabric |
| `python -m gpihost.cli pack MANIFEST -o OUT` | Build the complete frame list: block images, pin matrix, filter, soft reset, run. One hex frame per line. |

The packer follows the host rules above: it never writes 0xE22 by BLOCK_LOAD,
and it ends with a checked soft reset (0x04) and then a checked run write
(0x03).

### First test: toggle a pin with E2

Step 1. Reset. Hold `rst_n` low for several clocks, then release it.

Step 2. Check that the protocol pins are inputs. Read `uio_oe`: it must be
0x00. It stays 0x00 until a program enables an output. `uo_out[5:0]` read 0
because their output enables reset to off.

Step 3. Write the program. E2 gets two 1-clock slots that set pin 0 high and
low alternately.

```text
# file: toggle.pdl
ctrl pre=0 msb=0
timing T1 period=1
char HI e0=d1
char LO e0=d0
slot S0 timing=T1 next=S1 s0=HI
slot S1 timing=T1 next=S0 s0=LO
```

Step 4. Write the manifest. It routes E2 pin 0 (select value 8) to
`uo_out[0]` (pad O8, word 0xE18, output enable bit 6, so 0x48 = 72) and
starts E2 only (run mask 0x4).

```text
# file: toggle.json
{"e2": "toggle.pdl", "pinmat": {"0xE18": 72}, "run_mask": 4}
```

Step 5. Build the frames.

```text
# shell
cd tools
python -m gpihost.cli pack /path/to/toggle.json -o toggle.hex
```

This gives 11 frames. The last two are the checked register writes
`01 04 04 FF` (soft reset E2) and `01 03 04 F8` (run E2).

Step 6. Send every frame, in order, on the host link. Each must answer `A5`.
Between frames keep `ui_in[6]` high.

Step 7. Observe `uo_out[0]`. Expected: it changes level on every clock, a
25 MHz square wave at a 50 MHz clock.

Step 8. Read the status: `02 03` returns 0x04 (E2 running). `11 40 39 04 00`
plus its header CRC, a BLOCK_READ of 4 bytes at byte address 0x3940, returns
the 0xE50 word. Bits 31:28 show 0x4.

Step 9. Stop: `01 03 00 FC`, then read register 0x03 back, which must be 0.

The expected behaviour in step 7 is what the Python reference model of the
chip does with these frames. The cocotb test in `test/` loads a similar E2
program (together with an E0 program, a LUT fabric design and a pipe) into
the RTL of the whole chip and sees `uo_out[0]` change on every clock; this
exact frame list has been run on the model only, and nothing on silicon.

### The automated test (`test/`)

`test/test.py` (cocotb, Icarus Verilog) drives the chip only through its
Tiny Tapeout pins and checks, in order:

1. With the clock stopped and reset low, every output and output enable is 0.
2. After reset, a REG_WRITE sets the bit period to 2 and is answered.
3. The 22 frames of `test/smoke.trace` (E0 and E2 programs, a LUT fabric
   design, pin matrix, pipe configuration, soft reset, run) are each
   answered with HOST_IRQ and the byte `A5` on HOST_DOUT.
4. E2 toggles `uo_out[0]` on every clock.
5. The LUT fabric passes `uio_in[0]` to `uo_out[1]` through one flip-flop.
6. RTL only: the host link status is clean, and a word sampled by E0 went
   through the E0 to E2 pipe into E2's transmit shift register.
7. The 16 frames of `test/smoke_e0.trace` stop every block, load a UART
   transmitter into E0 (10 clocks per bit, line on `uo_out[2]`), write three
   bytes into the E0 transmit FIFO and start E0. The test decodes the three
   bytes from the pin. This is the check of the SRAM engine that also runs
   on the netlist.

`test/test_paths.py` adds seven path tests, one per scenario file
`test/paths_<name>.trace` (`events`, `peers`, `pads`, `reset`, `drive`,
`lookup`, `control`). Each loads a small program, runs it and compares the status words,
FIFO counts, pins and LUT fabric outputs with the values of the Python cycle
model. They reach the wires of the chip top that the smoke test does not use,
and read no signal inside the design.

Run them with `make` in `test/`. With `GATES=yes` the tests of the design that
was hardened run on its gate-level netlist: `test.py` and `test_paths.py` for
GPIHost (step 6 is then skipped with a logged reason, because those signals do
not exist in a netlist), `test_placeholder.py` for the placeholder. The header
of `test/Makefile` explains how it chooses; `test/README.md` gives the netlist
path.

### Reading a protocol result

For protocols that receive data, run the engine, then read 0xE50 for the RX
count, read the head word with BLOCK_READ at 0xE40 + engine (byte address
0x3900 + 4 x engine), and pop it with REG_WRITE 0x05. See the host rules above
for the order.

### What has been verified

The layout results below are from the layout run of 21 December 2026 (LibreLane
3.1.0.dev4, clock 20 ns), the layout of the current sources. The simulation
results are from 12 to 24 December 2026 on the same RTL. Timing corners: slow
1.08 V 125 C, typical 1.20 V 25 C, fast 1.32 V -40 C.

| Item | Status |
|---|---|
| Host link, configuration bridge, FIFOs and pin matrix, each in RTL simulation (`tools/verify/shell/`) | Every test bench passes (0 failed), and all 152 deliberately broken copies of these blocks (planted faults) are caught. |
| Pin matrix open-drain rule and input filter | Formally proven by k-induction on the pin matrix block (unbounded proof; the harness checks 24 steps). |
| Engines and LUT fabric, each in RTL simulation (`tools/verify/blocks/`) | 47 checks pass, 0 fail. E2 runs in lock-step with a reference engine (an earlier version of the same engine, so not an independent design) on random programs that must visit every slot and fire every reaction row. |
| Python reference model of the whole chip (`tools/gpihost/`) | 46 pytest tests pass. |
| Protocol scenarios (`tools/verify/protocols/`) | 16 of 16 checks pass: the model and the RTL give the same pins and FIFO words on every clock, and independent protocol checkers accept them. |
| Chip top (`tools/verify/top/`) | 18 checks pass, 0 fail. Of 74 planted faults in the chip top, 68 are caught by simulation, 3 by a structure check and 2 by lint only; the one survivor cannot be seen at any pin ([details](verification.md)). |
| Synthesis in the layout flow (typical corner, cell area, before placement) | 443,351 um2, as the flow's synthesis report gives it. Measured. |
| Layout (place and route) | Done. After placement and timing repair the cells take 590,025 um2 and the SRAM macro 49,488 um2; the tile is 52.9 % full. The router reports 0 design-rule errors and 0 antenna violations, and the layout matches the netlist (LVS, 0 differences). |
| Static timing, all three corners | No setup and no hold violation. Smallest setup margin on a path that ends at a flip-flop: +2.237 ns (slow corner). Smallest hold margin: +0.175 ns (fast corner). The flow repairs slew after global routing; 86 pins are still over the slew limit at the slow corner (10 typical, 2 fast; the fast ones are SRAM data inputs, at most 39 ps over a 0.380 ns limit). They are reported, not repaired. No pin is over the capacitance limit. |
| Hand-placed hold-delay cells of the latch write-data stages | All 116 are present and connected in the final netlist (`tools/verify/top/check_dly.py`). |
| Design-rule check | The Tiny Tapeout precheck, run locally, passes 10 of 10 checks, the KLayout SG13CMOS5L design-rule check included. Local KLayout 0.30.12; the submission precheck uses 0.30.8. The Magic design-rule check was not run. |
| Full-chip RTL test (`test/`, see above) | 8 of 8 tests pass (`test.py` and the seven path tests). |
| Gate-level simulation | The same 8 tests pass on the netlist of the routed layout (step 6 of `test.py` reads internal signals and is skipped). Functional cell models, no back-annotated delays. |
| Simulation with back-annotated delays, Magic design-rule check, the precheck on the Tiny Tapeout servers | Not done. |
| Silicon | Not available. |

Latency figures on this page, such as engine to pin, are in whole clocks
and come from simulation.


## External hardware

A host that drives the 4-pin link and the chip clock, for example:

- the Tiny Tapeout demo board's microcontroller (RP2350B on current boards,
  RP2040 on older ones), driving `ui_in[6]`, `ui_in[7]` and `clk`, and
  reading `uo_out[6]` and `uo_out[7]`. Use one PIO state machine: it makes
  the chip clock itself and moves the two host inputs and samples the two
  host outputs on that clock, with DMA feeding it. By estimate, plain
  software timing on the processor is too slow for the link at the chip
  clock. This was simulated against the RTL of the whole chip at 50 MHz:
  every frame of the smoke test is answered at N = 3 and 4 whatever the
  phase between the host's data and the clock; N = 1 and 2 work only with
  that phase set on the board. It has not been run on a board, and the PIO
  program has not been written yet.
- or any microcontroller or FPGA that can send bit-serial frames at the chip
  clock divided by N

The host supplies `clk` (design target 50 MHz) and `rst_n`. Link speed is
set by register 0x00 (N = 4 at reset). The host must sample `uo_out[6]` with
the same clock.

The device or bus being emulated connects to the protocol pins: P0..P7
(`uio`, bidirectional, open-drain capable), P8..P13 (`ui_in[5:0]`, inputs)
and O8..O13 (`uo_out[5:0]`, outputs). Pull-up resistors for open-drain buses
(for example I2C) are external. The I/O voltage is not stated in the sources
for this page; use the Tiny Tapeout board's level for the pads.

