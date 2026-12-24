# MicroPython host for GPIHost

Loads programs into the GPIHost chip from the microcontroller of the Tiny Tapeout demo board, and talks to the running
engines. The folder `examples/` mirrors the folder of the same name on the board, where the Tiny Tapeout SDK keeps one
package per project.

**Status.** Tested on an emulated RP2040 running MicroPython 1.29 against the RTL of the chip (`tools/verify/micropython/`).
Not run on a real board: no silicon exists. The RP2350B pin set and the project selection through the SDK are written
from the SDK's source and are untested.

## Put it on the board with Thonny

1. Connect the board by USB. In Thonny choose **Run > Configure interpreter > MicroPython (RP2040)** or **(RP2350)**,
   and the board's port.
2. Show the files: **View > Files**.
3. On the board, open `/examples` (create it if it is not there). On the computer, open `tools/micropython/examples`.
4. Right-click `tt_um_gaurav5_5_gpihost` and choose **Upload to /examples**.

## Use it

`Thonny shell`
```python
import examples.tt_um_gaurav5_5_gpihost as gpihost

gpihost.run()                 # four checks, then "RESULT: PASS"; no wires needed

chip = gpihost.open_chip()    # select the project, start the 50 MHz clock, reset the chip
chip.load("/examples/tt_um_gaurav5_5_gpihost/programs/uart.hex")
chip.write(b"hello")          # E0 sends the bytes at 115200 baud on uo_out[0], without a pause
print(chip.read(100))         # the bytes that E2 received on ui_in[0]; ends after 100 ms without a new one
chip.record("rx.bin", 1000)   # the same into a file; in Thonny, right-click the file and download it
chip.record_pins("pins.vcd")  # the levels of the 20 protocol pins, for a waveform viewer such as Surfer or GTKWave
```

To load your own protocol, pack it on the computer, upload the `.hex` file and give its path to `chip.load`:

`shell, repository root`
```sh
PYTHONPATH=tools python3 -m gpihost.cli pack my_protocol.json -o my_protocol.hex
```

| Call | What it does |
|---|---|
| `GPIHost(chip_hz, pins)` | The chip without the SDK. `pins` defaults to the demo board; see `PINS_RP2040` in `gpihost_link.py` for the form |
| `load(path)` | Resets the chip, sends every frame, returns their number. The last frame starts the engines |
| `push(engine, word)`, `pop(engine)` | One 32-bit word to or from an engine's FIFO. Engine 0 is E0, 2 is E2. `False` when full, `None` when empty |
| `write(data, engine, timeout_ms)` | Sends bytes with an engine that takes one byte per word from bits 7:0, as `uart_tx.pdl` does. Returns how many went in: fewer when the FIFO stayed full for `timeout_ms`. `write_words` sends whole words |
| `read(n, engine, timeout_ms, start)` | Up to n bytes from an engine that receives one byte per word in bits 31:24, as `uart_rx.pdl` does. `read_words` gives the whole words |
| `record(path, n, engine, timeout_ms, start)` | `read` into a file |
| `record_pins(path, samples, rate_hz, start)` | Samples the protocol pins and writes a `.vcd` file. Default: 4000 samples at 1 MHz, which is 4 ms |
| `status()` | Running blocks, FIFO counts, overflow flags |
| `stop()`, `reset()`, `close()` | Stop the engines; hardware reset; stop the clock and free the DMA channels |
| `reg_read`, `reg_write`, `block_read`, `block_load`, `send` | The frames of the datasheet |

`start` is a function that is called when everything is ready to receive, for example to send the request whose answer
you want.

A frame that the chip refuses or does not answer raises `LinkError`. When a receive FIFO overflowed, `read` and `record`
raise `LostData`: its `data` holds what did arrive, and the flag stays set until the next `load` or `reset`.

`open_chip` and `run` raise `RuntimeError` when the chip on the board does not contain the project, or when the Tiny
Tapeout SDK refuses to enable it because its index does not mark it as safe. If you know that the project is safe,
`open_chip(force=True)` and `run(force=True)` enable it anyway. Both need SDK 2.0.0 or later.

## How it works

One PIO state machine makes the chip clock and moves the four link pins in the same loop, so the link stays in step
with the clock whatever Python does. The loop cannot stall: with no frame to send it sends idle bits, and with nobody
reading it drops samples. The chip clock therefore never pauses while an engine runs.

`read` and `write` run as compiled code. Each round of `read` is one DMA stream: remove the last word, ask whether there
is a new one, fetch it. A word is removed only after its CRC was good, so a damaged answer is read again.

A round of `write` sends a word and asks whether there is room for the next. The chip takes a word before it checks the
frame, so the driver never sends a word twice: without a good answer it raises `LinkError`.

## Limits

- **Receiving:** one word takes 56 us on the emulated RP2040, so a continuous 115200 baud stream with one byte per word
  (87 us) fits. Faster streams must pack several bytes into a word. An RP2350 has not been measured.
- Read a continuous stream with one call: between two calls the FIFO holds only 4 words.
- **Sending:** one word takes 43 us on the emulated RP2040, so `write` keeps a 115200 baud line busy with one byte per
  word. Give it all the data in one call: each call, and each `push`, takes about 0.4 ms to start and end.
- `write` returns when the last word is in the FIFO. Up to 4 words are still to be sent then, so wait before `stop()` or
  `load()`.
- One direction at a time: while `write` runs, nothing is received beyond the 4 words of the receive FIFO.
- `read`, `record` and `write` cannot be stopped with Ctrl-C. They end when all is done or after `timeout_ms` without
  progress.
- The bit period stays at the reset value of 4 clocks. The driver refuses a write to register 0x00.
- `HOST_IRQ` marks the end of an answer, so the driver refuses an interrupt mask other than 0. Poll `status()`.
- The driver sets the RP system clock to a multiple of the chip clock: 100 MHz for a 50 MHz chip.
- It uses PIO block 1. Do not set the project clock with the SDK (`clock_project_PWM`) while the driver runs.
- Frames follow the present `docs/info.md`. If the block-load format of the chip changes, `block_load_frame` in
  `gpihost_link.py` and the `.hex` files must follow.
