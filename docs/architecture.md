# GPIHost architecture

**GPIHost is two time-slice engines and a small block of lookup tables behind a pin matrix.**
A protocol is not a hardware block. It is a table of *slots* that a host loads after reset. A slot
is one stretch of protocol time, for example one bit: how long it lasts, what each pin does at up
to four points inside it, and which conditions make the engine leave it early. Logic that is not a
timeline (glue, small counters, bit coding) goes into the lookup-table block instead.

[Registers, frames and address map](info.md) · [How it was verified](../tools/verify/README.md) · [Toolchain reference (PDF)](gpihost-tools/GPIH-TR-001_gpihost-toolchain-reference_v0.3.0.pdf)

```text
 host (microcontroller or FPGA)
   |  4 pins: frame strobe, data in, data out, interrupt
   v
 +------------------------------------------------------------------+
 | host link -> configuration bridge                                |
 +-----+--------------------+--------------------+-------------+----+
       | program            | data words         | program     | program
       v                    v                    v             v
 +-----------+   +--------------------+   +-----------+   +-----------+
 | E0        |<->| FIFOs              |<->| E2        |   | LUT block |
 | 64 slots  |   | host <-> engine,   |   | 32 slots  |   | 16 cells: |
 | in SRAM   |   | engine -> engine   |   | in latches|   | LUT4 +    |
 | slot >= 6 |   | pipes              |   | slot >= 1 |   | flip-flop |
 | clocks    |   +--------------------+   | clock     |   |           |
 +-----+-----+                            +-----+-----+   +-----+-----+
       | 4 signals                              | 4 signals     | 8 outputs
       v                                        v               v
 +------------------------------------------------------------------+
 | pin matrix: synchronise, filter, select, open drain              |
 +------------------------------------------------------------------+
   20 protocol pins: 8 bidirectional, 6 inputs, 6 outputs
```

## What has been built and measured

| Stage | Status |
|---|---|
| RTL simulation | Done, every block and the whole chip |
| Synthesis and layout | Done: routed, timing met at 50 MHz at three corners, which are the slow, typical and fast combinations of voltage and temperature (layout of 15 December 2026) |
| Gate-level simulation | Done with functional cell models, no extracted delays |
| Silicon | None |

Every number on this page was measured by the project on the committed sources, unless it is
marked *estimate* or *counted from the RTL*. Results of the tests are in
[the datasheet](info.md#what-has-been-verified).

## Why time-slice engines plus a LUT block

**The problem.** The chip is judged on protocols nobody designed into it. So it must not contain
a UART or an SPI block. It needs one mechanism that covers what every pin protocol is made of:
exact timing, driving and sampling pins, shifting data, and fast decisions.

**The engine.** Most protocols are written down as a bit time with things that happen at set
points in it: drive at the start, sample in the middle, release near the end. A slot stores
exactly that. One table entry describes a whole bit instead of one clock, so a UART transmitter
is 4 slots and one jump rule (shown below). Decisions do not wait for an instruction fetch: 16
jump rules are checked in parallel on every clock.

**The LUT block.** An engine has one timeline. Some jobs are not a timeline: combining two
engine outputs, a quadrature decoder, an arbiter, a checksum over bits that another block
produces. A LUT (lookup table) cell computes any function of 4 inputs. Sixteen of them with
flip-flops cover this glue without spending an engine on it.

**The alternatives.** About ten candidates were compared in the first week of December 2026.
The leading three were built as real RTL and run on hard cases such as an SPI target that
answers from a table and CAN resynchronisation. The size of the final chip was then set by
layout probes, because the tile has one horizontal routing layer and that layer fills before
the area does.

| Option | What was measured | Outcome |
|---|---|---|
| Four rule-table state machines (next state read from SRAM) | Needs two 512x32 SRAM macros | Not chosen |
| Pool of timers and shifters wired by a state table | Needs two 512x32 SRAM macros; never laid out as real RTL | Not chosen |
| Three time-slice engines plus the LUT block | Layout probe, 9 December: horizontal layer 86 % used, 1,294 routing overflows, tile 72.8 % full | Does not route |
| Two SRAM engines plus the LUT block, no fast engine | Layout probe, 9 December: routes, horizontal layer 57 % used | Fits, but the shortest slot is 6 clocks |
| **One SRAM engine, one latch engine, the LUT block** | Layout probe, 9 December: routes, horizontal layer about 58 % used | **Built.** Keeps 1-clock slots |

The probes of 9 December used earlier versions of the RTL; the figures of the committed chip are
in [Budget](#budget-what-the-tile-is-used-for).

**Why latches.** Program storage is the largest single use of cell area. A program bit in a
latch (a storage cell that is open for half a clock) takes 30.8 µm², plus one clock gate per
word; the same bit in a flip-flop with a load multiplexer takes 67.1 µm². Moving the engine's program words into latches made one engine 31 %
smaller (measured on 1 December on an earlier version of the engine). The price is a careful
write path, described under [Reset, load and run](#reset-load-and-run).

## One slot, step by step

This is the UART transmitter from the toolchain examples
([`uart_tx.pdl`](gpihost-tools/src/examples/uart_tx.pdl)), for a 50 MHz clock and 115,200 baud.

```text
# file: docs/gpihost-tools/src/examples/uart_tx.pdl
ctrl   pre=13 msb=0             # slice = pre+1 = 14 clocks, LSB first
timing BIT period=31            # one bit time

char   HI  e0=d1                # drive 1 at the start of the slot
char   LO  e0=d0                # drive 0 at the start of the slot
char   DAT e0=data              # drive the next TX bit and shift

slot   IDLE  timing=BIT rep=forever s1=HI        # line high, wait for data
slot   START timing=BIT s1=LO  next=DATA         # start bit
slot   DATA  timing=BIT rep=7 s1=DAT next=STOP   # 8 data bits
slot   STOP  timing=BIT s1=HI  next=IDLE         # stop bit

row    scope=IDLE when=fifo goto=START do=pull   # word waiting: load it
```

The words of the program, each used once in the same sense on the rest of this page:

| Word | Meaning | In the example |
|---|---|---|
| Slice | The engine's unit of time: `pre + 1` clocks, times 1, 4, 16 or 64 | 14 clocks |
| Timing set | A slot length in slices (1 to 64) and the slices at which events 1 to 3 happen | `BIT`: 31 slices = 434 clocks |
| Event | One of four points in a slot. Event 0 is the first clock of the slot | only event 0 is used |
| Waveform character | What one signal does at each of the four events | `LO`: drive 0 at event 0 |
| Slot | A timing set, one character per signal, a repeat count and a default next slot | `DATA` repeats 8 times |
| Reaction row | A jump rule: in this slot, when this condition holds, go to that slot and do one side action | leave `IDLE` when the transmit FIFO (the queue of words from the host) has a word, and load it |

What the line does, with the slot the engine is in:

```text
 slot      IDLE ...  | START        | DATA pass 1  | DATA pass 2  | ... | STOP         | IDLE
 clocks              | 434          | 434          | 434          |     | 434          |
 at event 0          | drive 0      | drive bit 0  | drive bit 1  |     | drive 1      |
 TX line   1         | 0            | bit 0        | bit 1        | ... | 1            | 1
```

And the three clocks around the jump out of `IDLE`:

```text
 clock        n-1        n          n+1
 slot         IDLE       START      START
 row          fires      -          -        the FIFO has a word; checked during clock n-1
 event 0      -          yes        -        first clock of the new slot
 TX pin       1          1          0        the pad flip-flop loads at the end of clock n
```

### What one engine does on one clock

Everything in this list happens inside a single clock, in both engines.

1. **Look.** Read the 4 input signals from the pin matrix and find their rising and falling edges.
2. **Evaluate.** Work out 16 *condition lines*: slot finished, bit count reached, transmit FIFO
   not empty, two masked 32-bit matches on the received bits, checksum correct, bit-stuffing
   error, two flags, one signal from the other engine or the LUT block, and six small lookup
   tables that the program defines over the inputs and their edges.
3. **Count.** Advance the slice counter. If this clock is one of the slot's four events, each of
   the 4 signals carries out its action: hold, drive 0, drive 1, drive the next data bit (or its
   inverse), release the pin, sample the pin into the receive shift register, or compare the pin
   with the data bit.
4. **Decide.** Check all 16 reaction rows at once. The lowest-numbered row whose slot and
   condition match wins: the engine jumps to its target slot and does its side action (push the
   received word to the FIFO, pull the next word to send, clear the counters, set or clear a
   flag, and on E0 look a byte up in a table). If no row fires and the slot's time is over, the engine
   takes the slot's default next slot.

Per engine there is one 32-bit receive shift register, one 32-bit transmit shift register, a
6-bit bit counter, a checksum register with a programmable polynomial of 1 to 16 bits, a
run-length counter for bit stuffing, and tables for 24 waveform characters, 8 timing sets, 16
reaction rows and 6 condition cells. The word formats are in the toolchain reference.
<!-- FREEZE: link the verification write-up at the top and in "What has been built" once it is committed -->
<!-- FREEZE: E2 gets a 32-bit shift register; the register list of this paragraph changes -->

## E0 and E2: the same engine with two kinds of slot memory

Both engines are the same core ([`ce_core.v`](../src/ce_core.v)). They differ only in where the
slot table lives, and that sets how short a slot can be. E0 keeps it in an SRAM macro, a
ready-made dense memory block of the process. E2 keeps it in latches.

| | E0 | E2 |
|---|---|---|
| Slots | 64 | 32 |
| Slot table | 256x32 SRAM macro, one port | 1,184 latches (32 slots of 37 bits) |
| Shortest slot | 6 clocks (120 ns at 50 MHz) | 1 clock (20 ns) |
| Table lookup | Yes: a 256-byte table in the same SRAM | No |
| Cost of the slot memory | about 6 µm² per bit (macro area / 8,192 bits, *estimate*) | about 46 µm² per bit (table with its read selector / 1,184 bits, *estimate*) |

**Why E0 needs 6 clocks.** The SRAM answers one clock after it is asked, and a 38-bit slot word
takes two reads. So E0 fetches the default next slot in the background while the current slot
runs; that takes 6 clocks. A jump by a reaction row cannot wait for a fetch, so E0 keeps the
target slot of each of its 16 rows in a latch cache (16 words of 38 bits), filled while the
engine is stopped. A slot entered by an early jump can need up to 10 clocks and the slot after
a table lookup 9. The assembler refuses a program that breaks these limits.

**Why E2 exists.** With the slot table in latches, the next slot word is selected in the same
clock in which the jump is decided. E2 can change slot on every clock. That is what short
pulses and fast line codes need: the test suite receives 10 Mbit/s Manchester code on E2, where
a half bit is 2 or 3 clocks.

**Why E0 exists.** By the estimate in the table an SRAM bit is about eight times cheaper, so E0 has twice the slots and room
for lookup tables. The test suite uses the lookup for an SPI target that answers each command
byte with a byte from a table, with no host in the loop.

The address map keeps a place for a second SRAM engine, E1. It is not built in this chip; its
addresses are unused.

## The LUT block

16 cells in 4 levels of 4 ([`bx_block.v`](../src/bx_block.v)). A cell is a 4-input lookup table
followed by a flip-flop.

```text
 60 external signals                      16 lanes               16 cells              8 outputs
 14 pins (synchronised)        each lane picks 1 of 64:   each LUT input picks    each output picks
  8 rising + 8 falling edges    the 60 signals or 4        1 of 16: lanes, cell    1 of 2 cell
 30 engine signals              cell flip-flops            outputs, 0              flip-flops
```

- **What it sees.** The pins, their edges, and from each engine its 4 outputs, a flag, a match
  signal and its FIFO events. 10 of the 30 engine signals belong to the unbuilt E1 position.
- **Where its outputs go.** To any output pin, to the output enable of a bidirectional pin, to
  any engine input, to the engines' "peer" condition line, and to a host register.
- **No loops through wires.** A cell reads the direct (unregistered) output only of cells in a
  lower level, so a path is at most 4 lookup tables long. Everything else goes through a
  flip-flop. Feedback is possible, one clock later.
- **How it is programmed.** 622 program bits. The toolchain maps a small Verilog module onto the
  block and checks the result against the module on random inputs. A serial CRC-8, a quadrature
  decoder and a 4-way arbiter are mapped this way in the test suite.

<!-- FREEZE: the LUT block becomes 40 cells of a new cell type with carry and enable; cell count, levels, the 622 bits and the picture change -->

## How data moves

### Host to chip: link and configuration bridge

The host link ([`gp_host_link.v`](../src/gp_host_link.v)) is a 4-pin serial link that runs on
the chip clock: frame strobe and data in, data out and an interrupt line. One bit lasts N
clocks; N is 4 after reset, which is 12.5 Mbit/s at 50 MHz. There are four frame types: write a
register, read a register, load a block of bytes, read a block of bytes. Block frames carry a
16-bit CRC.

The configuration bridge ([`gp_cfg_bridge.v`](../src/gp_cfg_bridge.v)) turns the byte stream of
a block load into 32-bit words and sends each word to the block that owns its address: E0, E2,
the LUT block, the pin matrix, or a FIFO. It also holds run control and soft reset, and gives
the host a read window on status, FIFO heads, pins and engine flags. A write to a block that is
running is dropped, so a program cannot change under a running engine.
<!-- FREEZE: new status bits in the read window -->

### Host to engine and engine to engine: FIFOs

Each engine has a transmit FIFO (host to engine) and a receive FIFO (engine to host), 4 words
of 32 bits each ([`gp_stream_fifos.v`](../src/gp_stream_fifos.v)). A FIFO is a small queue:
first in, first out. An engine takes a word with the side action `pull` and delivers one with
`push`.

A 2-bit setting per transmit FIFO replaces the host by another engine as its source. Then every
word one engine receives is the next word the other sends, with no host action. The test suite
uses this for a UART-to-SPI bridge: E0 receives UART frames, E2 sends them as SPI.

The FIFO block is written for three engine positions, so it holds six FIFOs. The pair of the
unbuilt E1 position has no engine attached.

### Chip to the outside: pin matrix

20 protocol pins: 8 bidirectional, 6 inputs, 6 outputs
([`gp_pinmat.v`](../src/gp_pinmat.v)).

```text
 input pin -> 2 flip-flops -> 3-sample filter -> pool of 24 -> each engine picks its 4 inputs
              (synchroniser)  (optional)         14 pins, 0, 1,
                                                 8 LUT outputs

 output pin <- flip-flop <- pick 1 of 22: 12 engine signal positions, 8 LUT outputs, 0, 1
```

- **Synchroniser.** Two flip-flops in a row on every input, so that a pin changing at any moment
  cannot upset the logic.
- **Filter.** An input changes only after three equal samples, so a spike of 1 or 2 clocks is
  dropped. It is off after reset and is switched on per pin.
- **Any pin, any role.** No pin belongs to an engine. Inputs and outputs are chosen by
  selectors that the host programs.
- **Output enable.** Each bidirectional pin is off, on, controlled by an engine (a slot can
  release the pin), or controlled by a LUT output.
- **Open drain.** A pin in this mode pulls low for 0 and lets go for 1, as I2C and 1-Wire need.
  The rule that such a pin never drives high, and the filter, are formally proven.

## Timing

**The clock.** The host supplies it. The layout is built for 50 MHz (20 ns) and meets it with
margin (see the budget). One clock is the chip's unit of time: every slot length is a whole
number of clocks, and every pin is sampled and driven on the clock.

**Pin latency, in whole clocks.**

| Path | Clocks | Status |
|---|---|---|
| Engine decides to drive, pin changes | 1 | simulation |
| Pin changes, engine sees it (filter off) | 2 | counted from the RTL |
| The same with the filter on | 5 | counted from the RTL |
| Pin changes, a reaction row jumps, the new slot drives a pin | 4 | counted from the RTL, not measured end to end |

**Faster and slower clocks.** The protocol tests also run the RTL at 40 MHz and 60 MHz, because
10 Mbit/s Manchester code needs a whole number of clocks per half bit. The layout has been
timed at 50 MHz only.

## Reset, load and run

1. **Reset.** `rst_n` clears every flip-flop. All output enables are off, so the protocol pins
   are inputs and the outputs are 0. This holds with the clock stopped.
2. **Clear.** Latches have no reset. In the first clock after reset the bridge opens every
   latch word while it holds the write data at 0. After that clock every program word reads 0.
3. **Load.** The host sends block-load frames. A latch word is written from a register that is
   loaded on the falling clock edge, so the data is steady while the latch is open; 116
   hand-placed delay cells give that path its hold margin.
4. **Prepare.** After a load, E0 reads its first slot, the next one and the 16 row targets from
   the SRAM into its registers and cache. The host waits until E0's busy bit is 0.
5. **Run.** The host writes a soft reset for each block and then sets its run bit. The soft
   reset releases the engine's pins and clears its counters. A stopped engine is held in slot 0.

Nothing is kept across a reset: the host loads the program again.
The exact frames and the rules for the host are in [info.md](info.md).

## Budget: what the tile is used for

One Tiny Tapeout tile of 8x4, IHP SG13 CMOS5L. Three sets of figures, from three stages.

**1. The tile after layout** (layout of 15 December 2026, LibreLane 3.1.0.dev4, clock 20 ns):

| Item | Area, µm² | Share of the tile core |
|---|---|---|
| Tile core | 1,208,170 | 100 % |
| Placed standard cells | 588,764 | 48.7 % |
| SRAM macro | 49,488.5 | 4.1 % |
| **Used** | **638,252** | **52.8 %** |

The rest is not spare logic area. Signals route on three metal layers and only one of them runs
horizontally. In this layout that layer is 57.4 % used (the two vertical layers 49.4 % and
12.1 %), with no overflow. The three-engine probe failed at 86 %.

| Result of the same layout | Value |
|---|---|
| Smallest setup margin, slow corner (1.08 V, 125 °C), paths ending at flip-flops | +2.161 ns of 20 ns |
| Smallest hold margin, fast corner (1.32 V, -40 °C) | +0.132 ns |
| Routing design-rule errors, antenna violations | 0, 0 |

**2. What the placed cells are** (same layout):

| Kind of cell | Area, µm² | Share |
|---|---|---|
| Storage: latches and flip-flops | 222,567 | 37.8 % |
| Logic gates | 173,852 | 29.5 % |
| Clock tree buffers | 85,832 | 14.6 % |
| Buffers added for timing | 58,540 | 9.9 % |
| Other buffers and inverters | 38,594 | 6.6 % |
| Clock gates of the latch words | 8,301 | 1.4 % |
| Antenna cells | 1,078 | 0.2 % |

The synthesised netlist of this layout has 5,610 latches, 1,011 flip-flops and 305 clock gates
in 443,351 µm² of cells. Layout adds the clock tree and the buffers.

**3. Area per block** (yosys 0.55 on the committed sources, every module kept separate, typical
corner 1.20 V 25 °C, cell area before placement: no wires, no clock tree, no buffers). The total
is 436,500 µm². It differs from the 443,351 µm² above because the layout flow flattens the
design and uses another mapping recipe.

| Block | Cell area, µm² | Share |
|---|---|---|
| E2: engine core | 91,674 | 21.0 % |
| E2: slot table in latches | 55,049 | 12.6 % |
| E0: engine core | 93,053 | 21.3 % |
| E0: SRAM slot-table control (prefetch, row cache, port arbiter) | 38,352 | 8.8 % |
| LUT block | 54,459 | 12.5 % |
| FIFOs | 46,202 | 10.6 % |
| Pin matrix | 21,773 | 5.0 % |
| Configuration bridge with the write-data stages | 18,534 | 4.2 % |
| Host link | 16,931 | 3.9 % |
| Top-level wiring | 474 | 0.1 % |
| **Total** | **436,500** | **100 %** |

The SRAM macro (49,488.5 µm²) is not in this table. Inside one engine core, 46 % is program
words in latches and 42 % is the sequencer, the reaction rows and the selectors; the rest is
the condition cells, the checksum register, the matchers and the run-length counter.

<!-- FREEZE: every figure of table 3 changes with the new LUT block and engine registers; tables 1 and 2 change with the next layout -->

**Where it went, in one sentence:** of the cell area in table 3, 64 % is the two engines, 12 %
the LUT block, 11 % the FIFOs, and 13 % everything that connects the chip to the host and the
pins.

## Follow the implementation

All sources are in [`src/`](../src/). The top module is `tt_um_gaurav5_5_gpihost`.

| File | What it is |
|---|---|
| [`project.v`](../src/project.v) | The chip top: wires the blocks, the SRAM macro and the pins |
| [`ce_core.v`](../src/ce_core.v) | One time-slice engine without its slot table: tables, sequencer, reaction rows, shift registers |
| [`ce_slotsram.v`](../src/ce_slotsram.v) | E0's slot table in the SRAM: prefetch, row-target cache, table lookup |
| [`ce_sramarb.v`](../src/ce_sramarb.v) | Arbiter in front of the single SRAM port |
| [`sram_bb.v`](../src/sram_bb.v) | Empty declaration of the SRAM macro for synthesis and lint |
| [`ce_eng_lat.v`](../src/ce_eng_lat.v) | E2: an engine core wired to a latch slot table |
| [`ce_slotlat.v`](../src/ce_slotlat.v) | E2's slot table in latches, read through one selector |
| [`ce_lutcell.v`](../src/ce_lutcell.v) | One condition cell of an engine: a 4-input lookup table over the engine's inputs and edges |
| [`lfsr_unit.v`](../src/lfsr_unit.v) | Checksum register with a programmable polynomial (CRC or pseudo-random sequence) |
| [`runlen_unit.v`](../src/runlen_unit.v) | Run-length counter for bit stuffing |
| [`match_row.v`](../src/match_row.v) | Masked compare of the received bits with a value |
| [`bx_block.v`](../src/bx_block.v) | The LUT block: lanes, cells, outputs (generated file) |
| [`bx_cell.v`](../src/bx_cell.v) | One LUT block cell: lookup table, input selectors, flip-flop |
| [`bx_wreg.v`](../src/bx_wreg.v) | One program word of the LUT block |
| [`ce_wcfg.v`](../src/ce_wcfg.v) | One program word, as latches behind a clock gate or as flip-flops |
| [`ce_lword.v`](../src/ce_lword.v) | The latches of one word |
| [`ce_lgate.v`](../src/ce_lgate.v) | The clock gate of one latch word |
| [`ce_wreg.v`](../src/ce_wreg.v) | A program word in flip-flops, for the few bits that need a reset value |
| [`gp_host_link.v`](../src/gp_host_link.v) | The 4-pin host link: frames, CRC, answers, interrupt |
| [`gp_cfg_bridge.v`](../src/gp_cfg_bridge.v) | Bytes to words, address decoding, run control, soft reset, read window |
| [`gp_wdr_stage.v`](../src/gp_wdr_stage.v) | Falling-edge write-data register and delay cells for the latch words of one block |
| [`gp_stream_fifos.v`](../src/gp_stream_fifos.v) | The FIFOs and the engine-to-engine pipes |
| [`gp_fifo.v`](../src/gp_fifo.v) | One FIFO in latch words |
| [`gp_pinmat.v`](../src/gp_pinmat.v) | Pin matrix: synchronisers, filter, input and output selectors, open drain |

The path from a program to the pins: program file, then the assembler and the LUT mapper in
[`tools/gpihost/`](../tools/gpihost/), then host frames, then the Python model of the chip or
the RTL. The two are compared clock by clock in
[`tools/verify/protocols/`](../tools/verify/protocols/).
