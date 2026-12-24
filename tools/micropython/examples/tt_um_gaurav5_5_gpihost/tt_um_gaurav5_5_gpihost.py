# SPDX-License-Identifier: Apache-2.0
"""tt_um_gaurav5_5_gpihost.py: select GPIHost on the Tiny Tapeout demo board and check that it works.

    import examples.tt_um_gaurav5_5_gpihost as gpihost
    gpihost.run()                    # the checks below, one line each
    chip = gpihost.open_chip()       # or: the chip, ready for chip.load(...)
"""

import time
from array import array

import rp2
from machine import Pin

from .gpihost_link import GPIHost, LostData

PROJECT = "tt_um_gaurav5_5_gpihost"
PROGRAMS = __file__.rsplit("/", 1)[0] + "/programs/"


# ---- part 1: board
def select_project(force=False):
    """Connect the project to the pins with the Tiny Tapeout SDK, then take the clock pin from the SDK.

    `force` enables the project even if the SDK's index does not mark it as safe."""
    try:
        from ttboard.demoboard import DemoBoard, RPMode
    except ImportError:
        print("no Tiny Tapeout SDK on this board: using the chip as it is connected")
        return
    tt = DemoBoard.get()
    if not tt.shuttle.has(PROJECT):
        raise RuntimeError("this chip does not contain " + PROJECT)
    design = tt.shuttle.get(PROJECT)
    if not design.enable(force):  # the SDK refuses, without an exception, a project not marked as safe in its index
        raise RuntimeError(
            "the Tiny Tapeout SDK did not enable %s (danger level: %s). If you know that it is safe, use force=True"
            % (PROJECT, design.danger_level_str)
        )
    tt.mode = RPMode.ASIC_RP_CONTROL
    tt.clock_project_stop()  # enable() starts the SDK's own clock
    tt.uio_oe_pico.value = 0  # the chip or the outside world drives the bidirectional pins, not the RP


def open_chip(chip_hz=50_000_000, force=False):
    select_project(force)
    return GPIHost(chip_hz)


# ---- part 2: checks
@rp2.asm_pio(out_init=rp2.PIO.OUT_HIGH)
def _wire():
    mov(pins, pins)


def check_toggle(chip):
    """E2 toggles uo_out[0] on every chip clock; reads at arbitrary times must see both levels."""
    chip.load(PROGRAMS + "toggle.hex")
    pin = Pin(chip.pins["uo_out"][0], Pin.IN)
    seen = set()
    for _ in range(200):
        seen.add(pin.value())
    running = chip.status()["run"] == 4
    chip.stop()
    return running and seen == {0, 1}


def check_uart(chip, text=b"GPI"):
    """E0 sends the bytes at 115200 baud on uo_out[0], E2 receives them on ui_in[0]. The RP is the wire between."""
    chip.load(PROGRAMS + "uart.hex")
    rx_pin = Pin(chip.pins["ui_in"][0], Pin.OUT, value=1)
    wire = rp2.StateMachine(5, _wire, in_base=Pin(chip.pins["uo_out"][0], Pin.IN), out_base=rx_pin)
    wire.active(1)
    got = bytearray()
    for b in text:
        chip.push(0, b)
        start = time.ticks_ms()
        word = None
        while word is None and time.ticks_diff(time.ticks_ms(), start) < 50:
            word = chip.pop(2)
        if word is not None:
            got.append(word >> 24)  # the receiver shifts from the top: the byte is in bits 31:24
    wire.active(0)
    Pin(chip.pins["ui_in"][0], Pin.OUT, value=1)  # back from the state machine to a plain output
    chip.stop()
    return got == text


# fmt: off
@rp2.asm_pio(sideset_init=rp2.PIO.OUT_HIGH, out_init=rp2.PIO.OUT_HIGH, out_shiftdir=rp2.PIO.SHIFT_RIGHT)
def _uart_sender():
    pull()             .side(1) [7]
    set(x, 7)          .side(0) [7]
    label("bit")
    out(pins, 1)                [6]
    jmp(x_dec, "bit")
# fmt: on


def check_stream(chip, count=32):
    """The RP sends bytes to ui_in[0] at 115200 baud without a pause; E2 receives them and none may be lost.

    At another chip clock the baud rate changes in proportion: a bit is 434 chip clocks."""
    chip.load(PROGRAMS + "uart.hex")
    try:
        good = receive_stream(chip, count)
    except LostData as exc:
        print(exc)
        good = False
    chip.stop()
    return good


def stream_bytes(count):
    """A sequence in which every byte value has its own successor, so that a lost or repeated byte shows."""
    values = []
    value = 1
    for _ in range(count):
        value = (value * 141 + 3) & 0xFF
        values.append(value)
    return values


def receive_stream(chip, count):
    sent = array("I", stream_bytes(count))
    rx_pin = Pin(chip.pins["ui_in"][0], Pin.OUT, value=1)
    sender = rp2.StateMachine(7, _uart_sender, freq=8 * chip.chip_hz // 434, out_base=rx_pin, sideset_base=rx_pin)
    dma = rp2.DMA()
    ctrl = dma.pack_ctrl(inc_write=False, treq_sel=8 + 3)
    dma.config(read=sent, write=sender, count=count, ctrl=ctrl, trigger=True)
    byte_ms = 10 * 434 * 1000 // chip.chip_hz + 1
    try:
        got = chip.read(count, timeout_ms=10 * byte_ms, start=lambda: sender.active(1))
    finally:
        sender.active(0)
        dma.close()
        Pin(chip.pins["ui_in"][0], Pin.OUT, value=1)
    return got == bytes(stream_bytes(count))


# fmt: off
@rp2.asm_pio(in_shiftdir=rp2.PIO.SHIFT_RIGHT, autopush=True, push_thresh=8)
def _uart_receiver():
    wait(0, pin, 0)
    set(x, 7)                  [10]
    label("bit")
    in_(pins, 1)
    jmp(x_dec, "bit")          [6]
# fmt: on


def check_write(chip, count=32):
    """E0 sends bytes at 115200 baud on uo_out[0]; the RP receives them and none may be missing."""
    chip.load(PROGRAMS + "uart.hex")
    good = send_stream(chip, count)
    chip.stop()
    return good


def send_stream(chip, count):
    text = bytes((64 + k) & 0xFF for k in range(count))  # readable, and a lost or repeated byte shows
    got = array("I", bytes(4 * count))
    pin = Pin(chip.pins["uo_out"][0], Pin.IN)
    receiver = rp2.StateMachine(6, _uart_receiver, freq=8 * chip.chip_hz // 434, in_base=pin)
    dma = rp2.DMA()
    ctrl = dma.pack_ctrl(inc_read=False, treq_sel=8 + 4 + 2)
    dma.config(read=receiver, write=got, count=count, ctrl=ctrl, trigger=True)
    receiver.active(1)
    byte_ms = 10 * 434 * 1000 // chip.chip_hz + 1
    try:
        sent = chip.write(text, timeout_ms=10 * byte_ms)
        time.sleep_ms(10 * byte_ms)  # the last words are still in the FIFO
    finally:
        receiver.active(0)
        dma.close()
    return sent == count and bytes(w >> 24 for w in got) == text


def main(chip_hz=50_000_000, force=False):
    chip = open_chip(chip_hz, force)
    failed = 0
    checks = (("toggle", check_toggle), ("uart", check_uart), ("stream", check_stream), ("write", check_write))
    for name, check in checks:
        if check(chip):
            print("PASS", name)
        else:
            print("FAIL", name)
            failed += 1
    chip.close()
    if failed:
        print("RESULT: FAIL")
    else:
        print("RESULT: PASS")
    return not failed
