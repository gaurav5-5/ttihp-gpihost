# Write a protocol for GPIHost

Build a UART (serial port) with **eight data bits, no parity and one stop
bit, at 115,200 baud**. The transmitter runs on engine E0 and the receiver on
engine E2, both at once. No UART exists in the silicon: the two are programs
of 10 and 17 lines, loaded over the host link.

Run this from the repository root. Python 3 is enough; these three commands
use only the standard library.

`shell`
```sh
export PYTHONPATH=$PWD/tools
mkdir -p docs/examples/out
python3 -m gpihost.cli pack docs/examples/uart.json -o docs/examples/out/uart.hex
python3 docs/examples/run_uart_model.py docs/examples/out/uart.hex
```

Look for `uart example on the model: ok`. The first command turns the two
programs into **18 host frames**. The second sends those frames to the Python
model of the chip, transmits three bytes, receives them again through a wire
from the output pin to an input pin, and reads them back as a host would.

**What has been run for this page.** Every command below was run on a fresh
clone, and its output is pasted as printed.

| Step | Status |
|---|---|
| Assembler and packer | Run |
| Python model of the chip | Run, passes |
| RTL (the Verilog of `src/`) in simulation, compared with the model on every pin in every clock | Run, 0 of 32,000 clocks differ |
| The same frames through the serial host link of the chip top | Not run. The test in `test/` sends a similar UART transmitter through the link |
| Silicon | Does not exist yet |

[Timing rules](#2-six-rules-of-timing) · [Transmit](#4-the-transmitter) · [Read a listing](#5-assemble-it-and-read-the-listing) · [Receive](#6-the-receiver) · [Frames](#7-pack-the-frames) · [Model](#8-run-it-on-the-model) · [RTL](#9-run-the-same-frames-on-the-rtl) · [Read back](#10-read-the-result-as-a-host-would) · [Checklist](#12-before-you-call-a-program-done)

## 1. The workflow

`workflow`
```text
 uart_tx.pdl ─┐
 uart_rx.pdl ─┼─ asm ──> words ─┐
 uart.json ───┘                 ├─ pack ──> uart.hex ──┬──> Python model   (seconds)
 (pins, which engines to start) ┘           18 frames  ├──> RTL simulation (about a minute)
                                                       └──> chip, over the 4-pin host link
```

| Step | You write or run | You get |
|---|---|---|
| Program | One `.pdl` file per engine | Slots, waveforms and reactions in text |
| Assemble | `gpihost.cli asm` | A list of 32-bit configuration words |
| Pack | A manifest (`.json`) and `gpihost.cli pack` | Host frames, one per line in hex |
| Check | A script around the model, then the RTL | Pin levels per clock and FIFO words |
| Load | Send the frames on the host link | The chip speaks the protocol |

The same `uart.hex` goes to all three targets. Nothing is rebuilt between the
model and the chip.

Words used on this page:

| Word | Meaning |
|---|---|
| Engine | A block that steps through numbered slots. This chip has two: E0 (64 slots, kept in an SRAM) and E2 (32 slots, kept in latches) |
| Signal | One of the four wires of an engine, `s0` to `s3`. The pin matrix connects a signal to a pin |
| Slot | One step of a program: how long it lasts and what each signal does |
| Row | A reaction: "in this slot, when this condition is true, jump there and do this" |
| FIFO | A first-in first-out queue of 32-bit words between the host and an engine, 4 words deep |
| Frame | One message from the host to the chip |
| Model | `tools/gpihost/gpmodel.py`, a Python program that does what the chip does, clock by clock |
| RTL | The Verilog source of the chip in `src/` |

[docs/info.md](info.md) is the datasheet: pins, the host link, the address
map and the host rules.

## 2. Six rules of timing

1. **Count in clocks.** A *slice* is `pre + 1` clocks. A slot lasts `period`
   slices and is repeated `rep + 1` times. With `pre=13` and `period=31` a
   slot pass lasts 31 x 14 = 434 clocks.
2. **Actions happen at the start of a slot pass.** `e0=` in a `char` line
   names the action at the first clock of each pass. A timing set can name up
   to three later points, `e1=`, `e2=`, `e3=`, counted in slices.
3. **Rows are tested in every clock.** The first row in the file that fires
   wins, and it beats the slot's own `next=`. The condition `rep_done` is
   true only in the last clock of the last pass.
4. **Pins cost clocks.** An engine output reaches its pin one clock later. An
   input passes two flip-flops before an engine sees it. An optional filter
   that removes 1- and 2-clock glitches adds more; it is off after reset and
   in this example.
5. **E0 needs time to fetch a slot.** A slot on E0 must last at least 6
   clocks, and 10 clocks if a row can enter it in the first clock of the slot
   before. The assembler refuses a shorter one. E2 has no such limit: a slot
   there can last one clock.
6. **A host frame is not instant on the chip.** The model applies a frame
   between two clocks. On the chip a frame arrives bit by bit, 4 clocks per
   bit after reset. Do not build protocol timing on the moment a frame
   arrives; put the data in a FIFO and let a row react to it.

## 3. The UART wire contract

1. The line idles high.
2. A frame is a start bit (0), 8 data bits with the least significant bit
   first, and a stop bit (1): 10 bits.
3. The clock is 50 MHz. At 115,200 baud a bit is 50,000,000 / 115,200 =
   434.03 clocks. The programs use 434 clocks, which is 115,207 baud, 0.006 %
   fast.
4. The transmitter drives pin O8 (`uo_out[0]`). The host gives it bytes
   through the transmit FIFO of E0.
5. The receiver reads pin P8 (`ui_in[0]`). It pushes each good byte into the
   receive FIFO of E2. A low pulse that is gone by the middle of the start bit
   is ignored. A byte whose stop bit is 0 is not pushed and sets the flag
   `flag0` of E2.

One byte, 0x47, as the transmitter sends it (clock numbers from the model run
of section 8):

`timing picture`
```text
 clock   101    535    969    1403   1837   2271   2705   3139   3573   4007   4442
 O8  ‾‾‾‾|______|‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾‾|____________________|‾‾‾‾‾‾|______|‾‾‾‾‾‾|____
         start     1      1      1      0      0      0      1      0    stop   start
                 bit 0                                            bit 7         (next byte)
```

## 4. The transmitter

[docs/examples/uart_tx.pdl](examples/uart_tx.pdl), without its header comment:

`docs/examples/uart_tx.pdl`
```text
ctrl   pre=13 msb=0             # one slice = pre+1 = 14 clocks; shift LSB first
timing BIT period=31            # one bit time = 31 slices

char   HI  e0=d1                # at the start of the slot: drive 1
char   LO  e0=d0                # at the start of the slot: drive 0
char   DAT e0=data              # at the start of the slot: drive the next TX bit, then shift

slot   IDLE  timing=BIT rep=forever s0=HI        # line high until a row leaves this slot
slot   START timing=BIT s0=LO  next=DATA         # start bit
slot   DATA  timing=BIT rep=7 s0=DAT next=STOP   # 8 data bits (7 extra repetitions)
slot   STOP  timing=BIT s0=HI  next=IDLE         # stop bit

row    scope=IDLE when=fifo goto=START do=pull   # a word is waiting: load it and go
```

Line by line:

1. `ctrl pre=13 msb=0` sets the slice to 14 clocks for the whole engine, and
   makes the shift registers work least significant bit first.
2. `timing BIT period=31` defines a *timing set* named `BIT`: 31 slices, so
   434 clocks. An engine has 8 timing sets.
3. Each `char` line defines a *waveform character*: what one signal does
   during a slot. `d1` drives 1, `d0` drives 0. `data` drives the lowest bit
   of the transmit shift register and then shifts it.
4. Each `slot` line is one step. `s0=HI` gives signal 0 the character `HI`.
   `next=` names the slot that follows. The first slot in the file is where
   the engine starts.
5. `IDLE` has `rep=forever`: it never ends by time. Only a row leaves it.
6. `DATA` has `rep=7`: it runs 8 times, one data bit per pass.
7. The `row` line is the only reaction. While the engine is in `IDLE`, the
   condition `fifo` is true when the transmit FIFO holds a word. The row then
   jumps to `START`, and `do=pull` moves the word from the FIFO into the
   transmit shift register. Bits 7:0 of the word are sent.

The program does not say which pin `s0` is. The manifest in section 7 does.

## 5. Assemble it and read the listing

`shell`
```sh
python3 -m gpihost.cli asm docs/examples/uart_tx.pdl -e 0 --sparse -o docs/examples/out/uart_tx.lst
cat docs/examples/out/uart_tx.lst
```

`-e 0` assembles for engine E0. Each output line is one word: four hex digits
of address inside the engine, then eight hex digits of data.

`docs/examples/out/uart_tx.lst`
```text
000080000001
000100000002
00021C000003
000300000001
010000000000
010100000002
010200000003
010300000000
020000000000
020100000002
020200000001
020300000003
022000FFFFDE
023000280141
02400000000D
```

| Address | Data | From the source | How to read it |
|---|---|---|---|
| `0000` | `80000001` | slot `IDLE` | Bit 31 = repeat for ever. Bits 4:0 = 1: signal 0 uses character 1 (`HI`) |
| `0001` | `00000002` | slot `START` | Signal 0 uses character 2 (`LO`) |
| `0002` | `1C000003` | slot `DATA` | Bits 30:26 = 7 extra repetitions. Character 3 (`DAT`) |
| `0003` | `00000001` | slot `STOP` | Character 1 (`HI`) |
| `0100`..`0103` | `0`, `2`, `3`, `0` | `next=` | The slot that follows slot 0, 1, 2, 3 |
| `0200` | `00000000` | built in | Character 0, `hold`: change nothing |
| `0201`..`0203` | `2`, `1`, `3` | the `char` lines | Action codes at the slot start: 2 = drive 1, 1 = drive 0, 3 = data |
| `0220` | `00FFFFDE` | `timing BIT` | Bits 5:0 = 30 = period - 1. The three fields of 63 mean "no later action point" |
| `0230` | `00280141` | the `row` | Target slot 1, condition line 2 (`fifo`), scope slot 0, action 2 (`pull`), enabled |
| `0240` | `0000000D` | `ctrl` | `pre` = 13 |

`--sparse` prints only the words the program sets. Without it the assembler
writes the *full image*, zero in every other word, so that nothing is left
over from an earlier program:

`shell`
```sh
python3 -m gpihost.cli asm docs/examples/uart_tx.pdl -e 0 -o docs/examples/out/uart_tx.cfg
wc -l < docs/examples/out/uart_tx.cfg
```

`output`
```text
195
```

The packer always loads the full image.

## 6. The receiver

[docs/examples/uart_rx.pdl](examples/uart_rx.pdl), without its header comment:

`docs/examples/uart_rx.pdl`
```text
ctrl   pre=13 msb=0             # one slice = 14 clocks; LSB first
timing HALF period=15           # start edge to the middle of the start bit
timing BIT  period=31           # one bit time
timing TAIL period=10           # the stop slot ends before the stop bit does

char   SMP e0=smp               # sample s0 into the RX shift register
char   CHK e0=cmp               # compare s0 with the TX data bit (0 here)

cell   FALL0 fn="a"     a=f0    # falling edge of s0
cell   FAIL  fn="a"     a=fail  # the start-bit check failed
cell   LOW0  fn="not a" a=s0    # s0 is low

slot   IDLE  timing=HALF start=c:FALL0 next=CHECK   # wait for the edge, then half a bit
slot   CHECK timing=BIT  s0=CHK next=DATA           # middle of the start bit: must be 0
slot   DATA  timing=BIT  rep=7 s0=SMP next=STOP     # middle of each data bit: sample
slot   STOP  timing=TAIL next=IDLE                  # middle of the stop bit

row    scope=CHECK when=c:FAIL   goto=IDLE            # it was a glitch: back to idle
row    scope=STOP  when=c:LOW0   goto=IDLE do=raise   # stop bit low: framing error
row    scope=STOP  when=rep_done goto=IDLE do=push    # good byte: push it
```

The idea is to move every slot boundary to the middle of a bit:

`timing picture`
```text
 P8   ‾‾‾‾|_______________|‾‾‾‾ bit 0 ‾‾‾‾|____ bit 1 ____| ... |‾‾‾‾‾ stop ‾‾‾‾‾‾‾‾‾
          ^ falling edge
 slot IDLE|--210--|-- CHECK 434 --|--- DATA 434 --|--- DATA ... --------|STOP|IDLE
                  ^ compare with 0^ sample bit 0                        ^ low here: framing error
```

What is new compared with the transmitter:

1. A `cell` line defines a *condition cell*: a small truth table over up to
   four wires of the engine. `f0` is "signal 0 fell in this clock", `s0` is
   its level, `fail` is a flag set by a failed compare. An engine has six
   cells.
2. `start=c:FALL0` makes `IDLE` wait. Its 210 clocks start to count only when
   the cell `FALL0` is 1, so the next slot begins near the middle of the start
   bit.
3. `CHECK` compares the line with 0 (`cmp`). A line that is high again sets
   `fail`, and the first row returns to `IDLE`. A short low pulse is dropped
   this way.
4. `DATA` samples the line 8 times (`smp`), once per bit, in the middle of
   each bit.
5. `STOP` begins in the middle of the stop bit. If the line is low there, the
   second row sets `flag0` (`do=raise`) and pushes nothing. Otherwise the third
   row pushes the receive shift register into the receive FIFO when the slot
   ends (`do=push`).
6. `STOP` lasts 140 clocks, not 434. The engine is back in `IDLE`, waiting for
   the next falling edge, before the stop bit is over.

The shift register takes each new bit at bit 31 and moves the older bits down.
After 8 samples the byte is in **bits 31:24** of the pushed word. The bits
below hold older bytes; the host ignores them (`byte = word >> 24`).
<!-- FREEZE: E2 gets a 32-bit shift register at the RTL freeze; re-run section 8 and re-paste the three FIFO words if their low bits change -->

Assemble it for E2 with `-e 2`:

`shell`
```sh
python3 -m gpihost.cli asm docs/examples/uart_rx.pdl -e 2 --sparse -o docs/examples/out/uart_rx.lst
cat docs/examples/out/uart_rx.lst
```

`docs/examples/out/uart_rx.lst`
```text
000002000000
000100100002
00021C100001
000300200000
010000000001
010100000002
010200000003
010300000000
020000000000
020100000006
020200000007
022000FFFFCE
022100FFFFDE
022200FFFFC9
023000080960
0231000D19A0
023200091820
02400000000D
02500008AAAA
0251000DAAAA
025200005555
```

The three words at `0250` are the cells. `0008AAAA` reads: truth table
`AAAA` (the output equals input `a`), and input `a` is wire 8, `f0`.

## 7. Pack the frames

The *manifest* says which program goes to which engine, how the pins are
connected, and which blocks to start.

`docs/examples/uart.json`
```json
{
  "e0": "uart_tx.pdl",
  "e2": "uart_rx.pdl",
  "pinmat": {"0xE02": "0x08", "0xE18": "0x40"},
  "run_mask": 5
}
```

| Key | Value | Meaning |
|---|---|---|
| `e0`, `e2` | file names | The program of each engine, relative to the manifest |
| `pinmat` `0xE02` | `0x08` | Input select of E2: signal 0 reads input 8, which is P8 (`ui_in[0]`) |
| `pinmat` `0xE18` | `0x40` | Output pad O8 (`uo_out[0]`): bit 6 enables it, bits 4:0 = 0 select signal 0 of E0 |
| `run_mask` | 5 | Start E0 (bit 0) and E2 (bit 2) |

The select numbers are in the "Address map" and "Pin matrix details" sections
of [docs/info.md](info.md).

`shell`
```sh
python3 -m gpihost.cli pack docs/examples/uart.json -o docs/examples/out/uart.hex
wc -l < docs/examples/out/uart.hex
cut -c1-42 docs/examples/out/uart.hex
```

`output`
```text
18
100000000101000080020000000300001c01000000
100004000100000000020000000300000000000000
100008600000000000020000000100000003000000
1080082000deffff00000000000000000000000000
10c008700041012800000000000000000000000000
1034090400000000002f50
104009180000000000000000000000000000000000
100020800000000002020010000100101c00002000
100024800001000000020000000300000000000000
100028600000000000060000000700000000000000
1080282000ceffff00deffff00c9ffff0000000000
10c028700060090800a0190d002018090000000000
1040291800aaaa0800aaaa0d005555000000000000
1000380c00000000000000000008000000be3b
104038380000000000000000000000000000000000
1080380400ff3f0000d8bb
010405fe
010305f9
```

Read the first line: `10` is the frame type BLOCK_LOAD, `0000` the byte
address, `0001` the length (0x0100 = 256 bytes, low byte first). Then come the
words of section 5, lowest byte first: `01000080` is 0x80000001, the slot
`IDLE`. Each BLOCK_LOAD ends with a 16-bit checksum.

| Frames | Words | What they load |
|---|---|---|
| 1 to 7 | 0x000..0x255 | The transmitter, full image of E0 |
| 8 to 13 | 0x800..0xA55 | The receiver, full image of E2 |
| 14 | 0xE00..0xE02 | Input selects. The last word is 0x08: E2 signal 0 reads P8 |
| 15 | 0xE10..0xE1D | The 14 output pads. Only O8 is enabled |
| 16 | 0xE20 | Input filter bypass, 0x3FFF = filter off on every input |
| 17 | `01 04 05 fe` | Soft reset of E0 and E2, with a check byte |
| 18 | `01 03 05 f9` | Run E0 and E2, with a check byte |

The packer follows the host rules of the datasheet so that you do not have
to:

| Host rule | What the packer does |
|---|---|
| Write all four bytes of a word in one frame | Every BLOCK_LOAD holds whole words |
| Soft reset a loaded block before its first run | Frame 17 comes before frame 18 |
| Change run control only with a checked register write | Frames 17 and 18 are register writes; no frame writes word 0xE22 |
| Leave nothing behind from an earlier program | It loads the full image of each engine and all pin matrix words |

One rule is left to you. **The packer assumes every block is stopped.** A
write to a running block is dropped, and the frame is still answered `A5`. On
a chip that is already running, first send `01 03 00 fc` (stop everything)
and read register 0x03 back.

Every frame must be answered with the byte `A5`. `3C` means a bad checksum or
check byte, `F0` an unknown frame type.

## 8. Run it on the model

`shell`
```sh
python3 docs/examples/run_uart_model.py docs/examples/out/uart.hex
```

`output`
```text
18 frames sent, 18 answered A5
O8 is high from clock 0; bytes pushed after clock 99; O8 changes at clocks 101 535 1837 3139 3573 4007 4442 ...
decoded from O8: 47 50 49
read back:
  status word 0xE50      host sends 1140390400466b chip answers 0000185054efa5
status 0xE50 = 50180000: run_ctrl=5, E0 tx_cnt=0, E2 rx_cnt=3
  E2 RX head 0xE42       host sends 1108390400ad34 chip answers 00000047bce3a5
  pop E2 (reg 0x05)      host sends 010504fe       chip answers a5
  E2 RX head 0xE42       host sends 1108390400ad34 chip answers 000047504a6ea5
  pop E2 (reg 0x05)      host sends 010504fe       chip answers a5
  E2 RX head 0xE42       host sends 1108390400ad34 chip answers 00475049cbafa5
  pop E2 (reg 0x05)      host sends 010504fe       chip answers a5
E2 RX FIFO words: 47000000 50470000 49504700
received bytes  : 47 50 49
after the pops  : E2 rx_cnt=0, rx_ovf=0
after a 100-clock low pulse : E2 rx_cnt=0, flag0=0
after a frame with stop low : E2 rx_cnt=0, flag0=1
uart example on the model: ok
```

What the script does, and what each line shows:

| Step | Script | Output line |
|---|---|---|
| Load and start | Sends the 18 frames | All 18 answered `A5` |
| Idle | Clocks the chip 100 times | O8 is high after the first clock: the line idles high |
| Transmit | Writes 0x47, 0x50, 0x49 into the E0 transmit FIFO, then clocks | The start bit falls at clock 101, two clocks after the write |
| Check the pin | Decodes O8 with its own small UART decoder | `47 50 49` |
| Receive | Feeds the level of O8 into P8 in every clock | E2 holds 3 words |
| Bad input | Drives P8 itself: a short low pulse, then a frame with a low stop bit | Nothing pushed; `flag0` is 0, then 1 |

Two things to take from the clock numbers:

1. Bit edges are 434 clocks apart (101, 535), as rule 1 says.
2. The second start bit falls at clock 4442, 4,341 clocks after the first.
   Back-to-back bytes have a stop bit of 435 clocks, because the `IDLE` slot
   needs one clock to see the next word.

The core of the script is two calls of the model:

`docs/examples/run_uart_model.py` (extract)
```python
chip = gpmodel.GPIHostOracle(n_sram=1)       # this chip has one SRAM engine (E0)
answers = [chip.apply_host_frame(f)[-1] for f in frames]
...
uo = chip.step(ui_in6=wire, uio_in=0)        # one clock; returns uo_out[5:0] after the edge
```

`apply_host_frame` takes one whole frame and returns the answer bytes.
`step` advances one clock with the given input pins. To test your own
protocol, copy the script and replace the decoder and the stimulus.

## 9. Run the same frames on the RTL

The RTL run needs Icarus Verilog (`iverilog`, `vvp`) and the simulation model
of the SRAM from the PDK, found through two environment variables.

`shell`
```sh
export PDK_ROOT=<your PDK root> PDK=ihp-sg13cmos5l
python3 docs/examples/run_uart_rtl.py docs/examples/out/uart.hex
```

`output`
```text
model O8 decodes to 47 50 49 | E2 RX FIFO 6F000000 6B6F0000 216B6F00 -> bytes 6F 6B 21 | status 50000000 | ok
rtl   O8 decodes to 47 50 49 | E2 RX FIFO 6F000000 6B6F0000 216B6F00 -> bytes 6F 6B 21 | status 50000000 | ok
model == rtl: 0 of 32000 clocks differ, FIFO words equal: True
uart example, model and RTL: ok
```

It took about a minute here. `--no-rtl` runs the model half only.

How the comparison works:

| Part | Model run | RTL run |
|---|---|---|
| Frames | `uart.hex`, plus three transmit FIFO words before the soft reset | The same list |
| Input pins | One level per pin per clock, made before the run | The same list |
| P8 stimulus | A low pulse, the bytes `6F 6B 21` from the UART generator of the test suite, then a frame with a low stop bit | The same |
| Design | `gpmodel.GPIHostOracle` | The blocks of `src/`, compiled by Icarus Verilog |
| Recorded | `uio_in`, `uio_out`, `uio_oe`, `uo_out` in every clock, and every receive FIFO word | The same |

The script then checks three things: the reference UART checker of the suite
decodes `47 50 49` from O8 in both runs, E2 pushed exactly the three good
bytes in both runs, and the two recordings are equal in all 32,000 clocks.

Here the input cannot be a wire from O8, because the RTL test bench reads its
input levels from a file written before the run. That is why the receiver gets
its own bytes.

The script uses the scenario library in `tools/verify/protocols/scenlib/`,
the same code that runs the 13 protocol scenarios of
[tools/verify/protocols/README.md](../tools/verify/protocols/README.md). The
work files of the RTL run are kept:

`shell`
```sh
ls tools/verify/protocols/out/sim/tutorial_uart
tail -2 tools/verify/protocols/out/sim/tutorial_uart/sim.log
```

`output`
```text
fifo.txt
ops.txt
out.txt
sim.log
stim.txt
RESULT: PASS (0 errors)
...
```

What this run does not cover:

| Not covered | Where it is covered |
|---|---|
| The serial host link. The test bench writes the bytes of each frame through a byte-wide port in place of the 4-pin link | `test/` drives the chip top through its pins only, and loads a UART transmitter into E0 (10 clocks per bit) over the link |
| `flag0` after the bad frame. It is not on a pin | Section 8, on the model only |
| Gate delays | Not simulated anywhere with back-annotated delays (see the datasheet) |

One known difference between model and RTL does not touch this example: the
table lookup of E0 is two clocks later in the RTL. The README of the protocol
suite describes it.

## 10. Read the result as a host would

A host reads received data in three steps. The frames are the ones the model
answered in section 8.

| Step | Host sends | Chip answers | Meaning |
|---|---|---|---|
| 1. Status | `11 40 39 04 00 46 6b` | `00 00 18 50` `54 ef` `a5` | BLOCK_READ of 4 bytes at byte address 0x3940 (word 0xE50). Data, checksum of the data, `A5` |
| 2. Head | `11 08 39 04 00 ad 34` | `00 00 00 47` `bc e3` `a5` | BLOCK_READ at byte address 0x3908 (word 0xE42): the oldest word in the E2 receive FIFO. Reading does not remove it |
| 3. Pop | `01 05 04 fe` | `a5` | Register 0x05, bit 2: remove that word from the E2 FIFO |

Data bytes come lowest byte first, so `00 00 18 50` is the word 0x50180000:

| Bits | Value | Meaning |
|---|---|---|
| 31:28 | 5 | Run control: E0 and E2 are running |
| 27:24 | 0 | No block is busy |
| 23:16 | 0x18 | E2: no overflow, receive count 3 (bits 21:19), transmit count 0 |
| 7:0 | 0x00 | E0: both FIFOs empty, so all three bytes have left |

<!-- FREEZE: the status word gets new status bits at the RTL freeze; update this table and the run_ctrl/rx_cnt line of section 8 -->

The rules for this sequence, from the datasheet:

1. Read the status first. Then read and pop **at most as many words as the
   count showed**. The head of an empty FIFO reads 0, which looks like data.
2. Pop with the checked register write to 0x05, not with a BLOCK_LOAD.
3. A FIFO holds 4 words. If the host is too slow, the overflow flag of that
   engine is set in the status word (`rx_ovf`) and stays set until the FIFO is
   flushed.
4. The byte is in bits 31:24 of each word: `47000000`, `50470000`,
   `49504700` give `47 50 49`.

`flag0` and the `fail` flag are in the telemetry word of the engine (word
0xE54 for E2, bits 16 and 17). That word can change between its bytes while
the engine runs. Read it twice and accept it when both reads agree, or stop
the engine first.

## 11. Variations

**Another rate.** Only `pre` and `period` change. 1 Mbaud is 50 clocks per
bit, for example 10 slices of 5 clocks:

`shell`
```sh
sed -e 's/pre=13/pre=4/' -e 's/period=31/period=10/' docs/examples/uart_tx.pdl > docs/examples/out/uart_tx_1m.pdl
python3 -m gpihost.cli asm docs/examples/out/uart_tx_1m.pdl -e 0 --sparse -o docs/examples/out/uart_tx_1m.lst
grep -E '^(0220|0240)' docs/examples/out/uart_tx_1m.lst
```

`output`
```text
022000FFFFC9
024000000004
```

This variant was assembled, not simulated. The receiver needs the same change
in its three timing sets: `HALF` about half a bit, `TAIL` shorter than a bit.

**The speed limit of E0.** At 8 clocks per bit the assembler stops, with the
reason and three ways out (rule 5):

`shell`
```sh
sed -e 's/pre=13/pre=0/' -e 's/period=31/period=8/' docs/examples/uart_tx.pdl > docs/examples/out/uart_tx_8.pdl
python3 -m gpihost.cli asm docs/examples/out/uart_tx_8.pdl -e 0 -o docs/examples/out/uart_tx_8.cfg
```

`output`
```text
gpihost: line 17: slot 'START' lasts 8 clocks, but this reaction row can enter it as early as clock 1 of slot 'IDLE', while the slot table is still fetching for an earlier slot change: it needs >= 10 clocks on E0 (make the slot longer, give it rep=forever, or keep the row from firing early with window=)
```

**The other engine.** The language is the same for both engines; `-e 2`
selects E2, which has no minimum slot length. The program that E0 refused
assembles there (exit status 0, no message):

`shell`
```sh
python3 -m gpihost.cli asm docs/examples/out/uart_tx_8.pdl -e 2 -o docs/examples/out/uart_tx_8.cfg
```

To move a program, change the key in the manifest (`e0` or `e2`) and the pin
select numbers: signals of E0 are output selects 0 to 3, signals of E2 are 8
to 11. E2 has 32 slots, E0 has 64, and only E0 has the table lookup.

**Glue logic in the LUT block.** Some line drivers want the opposite
polarity. The LUT block (`bx_block`, a small array of 4-input lookup tables
with a flip-flop each) can make it from a few lines of Verilog:

`docs/examples/tx_invert.v`
```verilog
module tx_invert (
    input  wire clk,
    input  wire rst_n,
    input  wire tx,
    output reg  tx_n
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_n <= 1'b0;
        end else begin
            tx_n <= ~tx;
        end
    end
endmodule
```

The manifest [docs/examples/uart_inv.json](examples/uart_inv.json) adds three
things: a `bx` entry that binds `tx` to the net `e0_pout0` (signal 0 of E0)
and `tx_n` to the block output `bo0`; the pad word `"0xE19": "0x4C"`, which
puts `bo0` on pin O9; and `run_mask` 13, which also starts the LUT block.
Packing it needs `yowasp-yosys` or `yosys` on `PATH`.

`shell`
```sh
python3 -m gpihost.cli pack docs/examples/uart_inv.json -o docs/examples/out/uart_inv.hex
wc -l < docs/examples/out/uart_inv.hex
python3 docs/examples/run_uart_model.py docs/examples/out/uart_inv.hex | grep -E "O9|example"
python3 docs/examples/run_uart_rtl.py docs/examples/out/uart_inv.hex
```

`output`
```text
22
O9 is the inverse of O8, 2 clock(s) later
uart example on the model: ok
model O8 decodes to 47 50 49 | E2 RX FIFO 6F000000 6B6F0000 216B6F00 -> bytes 6F 6B 21 | status D0000000 | ok
rtl   O8 decodes to 47 50 49 | E2 RX FIFO 6F000000 6B6F0000 216B6F00 -> bytes 6F 6B 21 | status D0000000 | ok
model == rtl: 0 of 32000 clocks differ, FIFO words equal: True
uart example, model and RTL: ok
```

Four more frames load the LUT block. The mapper also checks its result
against the Verilog over 600 clocks of random inputs before it writes a word.
Every output of the block is a flip-flop that resets to 0, and the block
needs the ports `clk` and `rst_n`.
<!-- FREEZE: the LUT block becomes 40 cells of a new cell type at the RTL freeze; re-run this variation and update the frame count, the net names, the 2-clock lag and the sentence on what the block is -->

## 12. Before you call a program done

1. The wire contract is written down: idle levels, bit order, bit time in
   clocks and the error it leaves, and what happens to a bad frame.
2. Every slot on E0 is long enough. The assembler checks this; do not lower
   its limit with `--minslot`.
3. The listing was read once: slot count, `next` fields and rows are what you
   meant.
4. Every frame of the pack is answered `A5` on the model.
5. The pins are checked by a decoder that knows nothing about the chip, not
   by looking at the waveform.
6. The bad cases were sent too. Here: a glitch and a frame with a low stop
   bit. A receive FIFO that overflows was not tried on this page.
7. The check fails when the program is wrong. Break one line and run it
   again.
8. Model and RTL agree in every clock with the same frames and stimulus.
9. The host side reads the status before every FIFO read, and pops no more
   than the count.
10. What was not run is written next to the result: host link, gate level,
    silicon.

When you are done, `rm -r docs/examples/out` removes the generated files.

Further reading: [docs/info.md](info.md) for the pins, frames, address map
and host rules; `docs/gpihost-tools/` for the toolchain reference manual
(every statement of the language, every word format, the Python interface);
[tools/verify/protocols/](../tools/verify/protocols/README.md) for 13 larger
programs, among them SPI with table lookup, 1-Wire, WS2812, Manchester at
10 Mbit/s and MIL-STD-1553.
