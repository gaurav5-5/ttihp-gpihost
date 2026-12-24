# MicroPython host against the RTL

Proves that the package in `tools/micropython/` loads and drives the chip. The unmodified MicroPython 1.29 firmware runs
on an emulated RP2040 ([rp2040js](https://github.com/wokwi/rp2040js)). Its pins are connected to the RTL of `src/`,
compiled by Verilator. The tests go in over the raw REPL, the way Thonny and `mpremote` do it. The files are
placed in the board's memory.

## Run it

`shell, repository root`
```sh
tools/verify/micropython/run_emulated.sh [checkout]     # JOBS=8 for more runs at once (default 4)
```

- **Tools on `PATH`:** `node` 18 or later with its headers, `npm`, `verilator`, `g++`, `python3`, `curl`.
- **Network:** the first run downloads the emulator, the firmware and the RP2040 boot ROM to `out/`. The firmware and
  the boot ROM are checked against their SHA-256.
- **Time:** 7 min 28 s with `JOBS=8` on a busy 12-core computer, including the build of the RTL model.

It prints one line per run and `RESULT: PASS` or `RESULT: FAIL`, and exits non-zero on any failure. Logs are in `out/`.

## What runs

| Run | Chip clock | What it checks |
|---|---|---|
| `toggle.hex`, `uart.hex` | | The packed programs are what the toolchain writes today |
| `uart-50mhz` | 50 MHz | Load the UART, send a byte, receive it. The harness also decodes the byte from the chip's pin itself |
| `toggle-50mhz` | 50 MHz | Load the toggle program and see it run |
| `stream-50mhz-delay-2`, `-5` | 50 MHz | 100 bytes at 115200 baud without a pause, none lost, at both ends of the delay range |
| `noise-50mhz` | 50 MHz | The same with damaged answers: they are read again and every byte is right |
| `write-50mhz` | 50 MHz | `write`: 60 bytes at 115200 baud. The harness sees on the chip's pin that all arrive, equally spaced |
| `write-noise-50mhz` | 50 MHz | The same with damaged FIFO flags: they are read again |
| `write-1mhz` | 1 MHz | A full FIFO, both engines, a FIFO that refuses the host, and a refused push that must not be repeated |
| `record-1mhz` | 1 MHz | `record`, time-outs, and `LostData` when the reader is late |
| `pins-1mhz` | 1 MHz | `record_pins`: a byte that E0 sends is decoded from the `.vcd` file |
| `long-50mhz` | 50 MHz | A 256-byte answer and the packer's longest frame |
| `link-50mhz-delay-2` to `-5` | 50 MHz | Short frames with 2 to 5 system clocks (20 to 50 ns) from a chip clock edge to the PIO seeing the output |
| `api-2mhz` | 2 MHz | Refused frames, refused settings, FIFO limits, 100 exchanges in a row |
| `run-2mhz` | 2 MHz | `gpihost.run()`, twice in one session |
| `select-2mhz` | 2 MHz | `open_chip()` with a stand-in for the Tiny Tapeout SDK: a safe project, a refused one, a forced one, a missing one |
| `fault-dead`, `fault-din` | 50 MHz | The test can fail: a chip that never answers, and host data three clocks late |
| `fault-pauses` | 50 MHz | The spacing check can fail: the bytes are sent one by one, too slowly |

Every run also checks that all chip clock periods are equal while the state machine runs, and that no host pin changes
on the rising clock edge.

## Corrections to the emulator

`emulate.mjs` changes four things in rp2040js 1.4.4, because a pass would mean little without them:

1. It steps CPU, PIO, DMA and chip together, one system clock at a time, with the PIO clock divider. The emulator runs
   the PIO in bursts without the divider.
2. It does not step disabled state machines.
3. `PULL IFEMPTY` and `PUSH IFFULL` depend on the shift count alone, as the RP2040 and RP2350 datasheets say. The
   emulator ignores the bit when autopull or autopush is off.
4. The delay cycles of a PIO instruction pass. The emulator only counts them.

## Not covered

- The RP2350 and its pin set: the emulator does not have them.
- The real Tiny Tapeout SDK. `select-2mhz` uses a stand-in written from its source.
- Pad and board delays within a system clock, and signal quality.
- The emulator cannot write flash, so the files sit on a RAM disk.
