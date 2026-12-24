# SPDX-License-Identifier: Apache-2.0
"""gpihost_link.py: load and talk to the GPIHost chip from MicroPython on an RP2350 or RP2040.

One PIO state machine makes the chip clock and moves the four host link pins on that same clock, so the link has no
timing of its own to get wrong. DMA carries the bits between memory and the state machine.

    chip = GPIHost()                 # 50 MHz chip clock, pins of the Tiny Tapeout demo board; resets the chip
    chip.load("programs/uart.hex")   # the output of `python3 -m gpihost.cli pack`
    chip.push(0, 0x47)               # a word for the transmit FIFO of engine E0
    chip.write(b"hello")             # bytes for E0, fast enough to keep a 115200 baud line busy
    chip.pop(2)                      # a word from the receive FIFO of engine E2, or None
    chip.read(100)                   # up to 100 bytes received by E2, fast enough for a continuous 115200 baud stream
    chip.record("rx.bin", 1000)      # the same into a file
    chip.record_pins("pins.vcd")     # the levels of the protocol pins, for a waveform viewer

The chip clock runs from GPIHost() until close(), whatever the Python code does in between.
Host link and host rules: docs/info.md of the GPIHost repository.
"""

import os
import time
from array import array
from time import ticks_diff, ticks_us
from binascii import unhexlify

import machine
import micropython
import rp2
from machine import Pin, disable_irq, enable_irq
from uctypes import addressof


# ---- part 1: pins of the two demo boards
# GPIO numbers, bit 0 first. The link needs ui_in[6], ui_in[7] adjacent and uo_out[6], uo_out[7] adjacent.
PINS_RP2350B = {  # demo board v3 (class GPIOMapTTDBv3 of the Tiny Tapeout SDK)
    "clk": 16,
    "rst_n": 14,
    "ui_in": (17, 18, 19, 20, 21, 22, 23, 24),
    "uo_out": (33, 34, 35, 36, 37, 38, 39, 40),
    "uio": (25, 26, 27, 28, 29, 30, 31, 32),
    "gpio_base": 16,
}
PINS_RP2040 = {  # older demo boards (class GPIOMapTT06 of SDK v2.0.4)
    "clk": 0,
    "rst_n": 1,
    "ui_in": (9, 10, 11, 12, 17, 18, 19, 20),
    "uo_out": (5, 6, 7, 8, 13, 14, 15, 16),
    "uio": (21, 22, 23, 24, 25, 26, 27, 28),
    "gpio_base": 0,
}


def is_rp2350():
    return "RP2350" in os.uname().machine


def board_pins():
    if is_rp2350():
        return PINS_RP2350B
    return PINS_RP2040


# ---- part 2: PIO program
CLOCKS_PER_BIT = 4  # bit period N of the chip after reset (register 0x00); the PIO program is written for it
IDLE_WORD = 0x55555555  # 16 link bits of HOST_FRM_N = 1, HOST_DIN = 0
PIO_BLOCK = 1  # the SDK's own PIO clock uses block 0


# One pass is one link bit: 4 chip clocks of 2 PIO cycles. HOST_DOUT and HOST_IRQ are sampled in every clock,
# HOST_FRM_N and HOST_DIN change on a falling clock edge, half a clock before the chip samples them.
# Nothing here can stall, so the chip clock never stops: with an empty TX FIFO the pull takes the idle word from X,
# with a full RX FIFO the push drops its word.
@rp2.asm_pio(
    sideset_init=rp2.PIO.OUT_LOW,
    out_init=(rp2.PIO.OUT_HIGH, rp2.PIO.OUT_LOW),
    out_shiftdir=rp2.PIO.SHIFT_RIGHT,
    in_shiftdir=rp2.PIO.SHIFT_RIGHT,
    pull_thresh=32,
    push_thresh=32,
)
def _link_program():
    # fmt: off
    wrap_target()
    in_(pins, 2)           .side(1)
    out(pins, 2)           .side(0)
    in_(pins, 2)           .side(1)
    pull(ifempty, noblock) .side(0)
    in_(pins, 2)           .side(1)
    nop()                  .side(0)
    in_(pins, 2)           .side(1)
    push(iffull, noblock)  .side(0)
    wrap()
    # fmt: on


@rp2.asm_pio(in_shiftdir=rp2.PIO.SHIFT_RIGHT, autopush=True, push_thresh=32)
def _sample_program():
    in_(pins, 32)


# ---- part 3: frames
OP_REG_WRITE = 0x01
OP_REG_READ = 0x02
OP_BLOCK_LOAD = 0x10
OP_BLOCK_READ = 0x11

ANSWER_OK = 0xA5
ANSWER_TEXT = {0x3C: "checksum error", 0xF0: "unknown opcode"}

REG_DIVIDER = 0x00
REG_IRQ_MASK = 0x02
REG_RUN = 0x03
REG_BUSY = 0x04
REG_RX_POP = 0x05  # write: pop; read: FIFO flags, bit 3 + engine = receive FIFO not empty
REG_OVERFLOW = 0x07  # bit engine = receive FIFO overflow

ADDR_TX_PUSH = 0x38C0  # word 0xE30 + engine
ADDR_RX_HEAD = 0x3900  # word 0xE40 + engine
ADDR_STATUS = 0x3940  # word 0xE50


class LinkError(Exception):
    """The chip did not answer, or it refused a frame."""


class LostData(LinkError):
    """A receive FIFO overflowed. `data` holds what was received; the flag stays set until load() or reset()."""

    def __init__(self, text, data):
        super().__init__(text)
        self.data = data


_CRC = tuple(n * 0x1021 for n in range(16))  # the CRC of each nibble value; none of them overflows 16 bits


def crc16(data):
    """CRC-16/CCITT-FALSE: polynomial 0x1021, start 0xFFFF, no reflection, no final xor."""
    crc = 0xFFFF
    for b in data:
        crc = ((crc << 4) & 0xFFFF) ^ _CRC[(crc >> 12) ^ (b >> 4)]
        crc = ((crc << 4) & 0xFFFF) ^ _CRC[(crc >> 12) ^ (b & 15)]
    return crc


def _with_crc(body):
    crc = crc16(body)
    return body + bytes((crc >> 8, crc & 0xFF))


def reg_write_frame(addr, value):
    return bytes((OP_REG_WRITE, addr, value, ~(addr ^ value) & 0xFF))


def reg_read_frame(addr):
    return bytes((OP_REG_READ, addr))


def block_load_frame(addr, data):
    n = len(data)
    return _with_crc(bytes((OP_BLOCK_LOAD, addr & 0xFF, addr >> 8, n & 0xFF, n >> 8)) + bytes(data))


def block_read_frame(addr, n):
    return _with_crc(bytes((OP_BLOCK_READ, addr & 0xFF, addr >> 8, n & 0xFF, n >> 8)))


def _answer_length(frame):
    if frame[0] == OP_BLOCK_READ:
        return (frame[3] | (frame[4] << 8)) + 3  # data, CRC high, CRC low, A5
    return 1


def _check_frame(frame):
    """Refuse the two register writes that would break this driver."""
    if frame[0] == OP_REG_WRITE and frame[1] == REG_DIVIDER and frame[2] != CLOCKS_PER_BIT:
        raise ValueError("the PIO program needs bit period %d" % CLOCKS_PER_BIT)
    if frame[0] == OP_REG_WRITE and frame[1] == REG_IRQ_MASK and frame[2] != 0:
        raise ValueError("HOST_IRQ marks the end of an answer here; keep the interrupt mask 0 and poll status()")

# ---- part 4: the link: state machine, DMA, one exchange
SAMPLES_PER_WORD = 16  # one (HOST_DOUT, HOST_IRQ) pair per chip clock, 2 bits each
TX_WORDS = 160  # frames of up to 318 bytes; the packer's longest is 263
RX_WORDS = 1024
# Words captured beyond the frame and its answer: 4 old ones from the FIFO, and the time between the start of the
# capture and the start of the frame (64 words are 20 us at 50 MHz).
RX_SLACK = 80
IRQ_BITS = 0xAAAAAAAA  # the HOST_IRQ bit of all 16 samples of a word

# every byte value as 8 link bits, lowest first: pairs of HOST_FRM_N = 0 (even places) and HOST_DIN (odd places)
_SPREAD = array("H", (sum(((b >> i) & 1) << (2 * i + 1) for i in range(8)) for b in range(256)))


def _set_system_clock(chip_hz):
    """Pick a system clock that is a whole multiple of the PIO rate (2 cycles per chip clock): no divider jitter."""
    if is_rp2350():
        limit = 150_000_000
    else:
        limit = 133_000_000
    pio_hz = 2 * chip_hz
    if not 100_000 <= chip_hz <= limit // 2:
        raise ValueError("chip clock out of range")
    for div in range(limit // pio_hz, 0, -1):
        if div * pio_hz < 48_000_000:
            break
        try:
            machine.freq(div * pio_hz)
            return
        except ValueError:
            pass  # the PLL cannot make this one
    raise ValueError("no system clock fits a chip clock of %d Hz" % chip_hz)


class Link:
    """The four host link pins, the chip clock and the chip reset."""

    def __init__(self, chip_hz, pins):
        self.chip_hz = chip_hz
        self.pins = pins
        _set_system_clock(chip_hz)
        pio = rp2.PIO(PIO_BLOCK)
        base = Pin(pins["gpio_base"])
        if hasattr(pio, "gpio_base") and pio.gpio_base() != base:
            pio.gpio_base(base)
        self._rst_n = Pin(pins["rst_n"], Pin.OUT, value=0)
        self._dout = Pin(pins["uo_out"][6], Pin.IN)
        self._irq = Pin(pins["uo_out"][7], Pin.IN)
        self._sm = rp2.StateMachine(PIO_BLOCK * 4)
        self._tx = array("H", bytes(4 * TX_WORDS))  # filled in halves (8 link bits), sent in 32-bit words
        self._rx = array("I", bytes(4 * RX_WORDS))
        self._tx_dma = rp2.DMA()
        self._rx_dma = rp2.DMA()
        dreq = PIO_BLOCK << 3
        self._tx_ctrl = self._tx_dma.pack_ctrl(inc_write=False, treq_sel=dreq, high_pri=True)
        self._rx_ctrl = self._rx_dma.pack_ctrl(inc_read=False, treq_sel=dreq + 4, high_pri=True)
        self.reset()

    def _start_clock(self):
        sm = self._sm
        sm.init(
            _link_program,
            freq=2 * self.chip_hz,
            in_base=self._dout,
            out_base=Pin(self.pins["ui_in"][6]),
            sideset_base=Pin(self.pins["clk"]),
        )
        sm.put(IDLE_WORD)
        sm.exec("pull()")
        sm.exec("mov(x, osr)")  # the word the pull takes when there is no frame
        sm.active(1)

    def _stop_clock(self):
        self._sm.active(0)
        self._sm.exec("nop()")  # its side-set value is 0: the clock pin rests low

    def reset(self):
        """Hardware reset. rst_n rises while the clock stands still, so all flip-flops leave reset together."""
        self._rst_n.init(Pin.OUT, value=0)
        self._start_clock()
        time.sleep_us(100)
        self._stop_clock()
        self._rst_n.value(1)
        self._rst_n.init(Pin.IN, Pin.PULL_UP)  # the board has a reset button on this line
        time.sleep_us(10)
        self._start_clock()
        time.sleep_us(100)

    def close(self):
        self._stop_clock()
        self._tx_dma.close()
        self._rx_dma.close()

    def _encode(self, frame):
        """Frame bytes to link bits in the TX buffer; returns the number of words."""
        if len(frame) + 2 > 2 * TX_WORDS:
            raise ValueError("frame too long: %d bytes" % len(frame))
        tx = self._tx
        spread = _SPREAD
        k = 0
        carry = 0  # a frame starts with one empty bit (0, 0), so every byte sits one bit later
        for b in frame:
            bits = spread[b]
            tx[k] = ((bits << 2) & 0xFFFF) | carry
            carry = bits >> 14
            k += 1
        tx[k] = carry | 0x5554  # last bit, then idle
        tx[k + 1] = 0x5555
        return k // 2 + 1

    def exchange(self, frame):
        """Send one frame; return the answer bytes. Raises LinkError when the chip does not answer."""
        _check_frame(frame)
        count = _answer_length(frame)
        n_tx = self._encode(frame)
        sent = (1 + 8 * len(frame)) * CLOCKS_PER_BIT
        n_rx = (sent + (10 * count + 2) * CLOCKS_PER_BIT) // SAMPLES_PER_WORD + RX_SLACK
        if n_rx > RX_WORDS:
            raise ValueError("answer too long: %d bytes" % count)
        rx_dma = self._rx_dma
        tx_dma = self._tx_dma
        rx_dma.config(read=self._sm, write=self._rx, count=n_rx, ctrl=self._rx_ctrl)
        tx_dma.config(read=self._tx, write=self._sm, count=n_tx, ctrl=self._tx_ctrl)
        state = disable_irq()  # the frame must start soon after the capture
        rx_dma.active(1)
        tx_dma.active(1)
        enable_irq(state)
        limit_ms = n_rx * SAMPLES_PER_WORD * 1000 // self.chip_hz + 20
        start = time.ticks_ms()
        while rx_dma.active():
            if time.ticks_diff(time.ticks_ms(), start) > limit_ms:
                rx_dma.active(0)
                tx_dma.active(0)
                raise LinkError("the capture did not end: is the chip clock running?")
        return self._decode(count, sent // SAMPLES_PER_WORD, n_rx)

    def _decode(self, count, first, n_rx):
        """The last `count` answer bytes before HOST_IRQ, which rises one bit slot after the last byte."""
        rx = self._rx
        k = first
        while k < n_rx and not rx[k] & IRQ_BITS:
            k += 1
        if k == n_rx:
            raise LinkError("no answer from the chip")
        end = k * SAMPLES_PER_WORD
        word = rx[k] >> 1
        while not word & 1:
            word >>= 2
            end += 1
        # an answer byte is 10 slots: 0, 8 data bits (lowest first), 0. Read every slot in its middle.
        pos = end - 10 * count * CLOCKS_PER_BIT + CLOCKS_PER_BIT // 2
        if pos < 0:
            raise LinkError("answer cut short")
        answer = bytearray(count)
        for i in range(count):
            bits = 0
            for j in range(10):
                bits |= ((rx[pos >> 4] >> (2 * (pos & 15))) & 1) << j
                pos += CLOCKS_PER_BIT
            if bits & 0x201:
                raise LinkError("damaged answer")
            answer[i] = bits >> 1
        return bytes(answer)


# ---- part 5: the fast receive and transmit loops
# Receiving:
# One round is one DMA stream of up to three frames: pop the word of the round before, read the FIFO flags, read the
# head of the FIFO. The head is read after the flags, so a word that the flags show is already there. A pop is sent
# only for a word that was received with a good CRC: a blind pop could destroy a word that arrives just before it.
# The rounds, which are also the values of `state` in _receive:
#   0  flags, head            nothing to pop
#   1  pop, flags, head       after a word
#   2  pop, overflow flags    after the last word
#   3  overflow flags         after a time without words
_ANSWERS = (2, 3, 2, 1)
_GAP_BITS = 20  # idle bits after a register frame: its answer takes 10 bits, and about 3 to start and to end

# places in the context array of _receive
_C_RX_DMA = 0
_C_TX_DMA = 1
_C_RX_CTRL = 2
_C_TX_CTRL = 3
_C_RX = 4
_C_CRC = 5
_C_IRQ_BITS = 6
_C_WANT = 7
_C_BYTES = 8
_C_ENGINE = 9
_C_TIMEOUT = 10
_C_OVERFLOW = 11
_C_RETRIES = 12
_C_ROUNDS = 13  # 4 per round: address, transmit words, capture words, answers
_C_SIZE = 29  # 4 rounds; _transmit has 3 and keeps two more values behind them

# Transmitting. The rounds, which are also the values of `state` in _transmit:
#   0  flags                  is there room?
#   1  push, flags            a word, and whether there is room for the next
#   2  overflow flags         after the last word
# The host is the only one that fills the FIFO, so room that the flags showed stays. The chip writes a word before it
# checks the frame, so a push without a good answer is never repeated: the engine may be sending the word already.
_PUSH_ANSWERS = (1, 2, 1)
_C_SPREAD = 25  # behind the 3 rounds
_C_HEAD_CRC = 26  # the CRC of a push frame up to its data


def _stream(frames, align=False):
    """Frames with idle bits between them as words for the state machine.

    With `align` every byte of a frame fills one half of a word, so that it can be replaced."""
    bits = []  # one link bit per entry: HOST_FRM_N + 2 * HOST_DIN
    for frame in frames:
        while align and len(bits) % 8 != 7:
            bits.append(1)
        bits.append(0)
        for b in frame:
            for i in range(8):
                bits.append(((b >> i) & 1) << 1)
        bits.extend([1] * _GAP_BITS)
    while len(bits) % 16:
        bits.append(1)
    words = array("I")
    for k in range(0, len(bits), 16):
        word = 0
        for i in range(16):
            word |= bits[k + i] << (2 * i)
        words.append(word)
    return words


@micropython.viper
def _receive(w: int, bits: int, have: int, ctx: ptr32, out: ptr32) -> int:
    """Take words from a receive FIFO. Returns how many, -1 for a dead link, -2 for a pop with an unclear result.

    The compiler keeps the first three parameters in registers, so the busiest variables stand there; pass 0."""
    ones = 0x01010101
    gather = 0x01020408  # as a factor it brings bits 0, 8, 16, 24 together in bits 24 to 27
    rx_dma = ptr32(ctx[0])
    tx_dma = ptr32(ctx[1])
    rx = ptr32(ctx[4])
    crc_table = ptr16(ctx[5])
    irq_bits = ctx[6]
    want = ctx[7]
    out8 = ptr8(out)
    engine = ctx[9]
    timeout = ctx[10]
    state = 0
    got = 0
    errors = 0
    quiet = 0
    since = ticks_us()
    while True:
        # ---- one exchange
        r = 13 + (state << 2)
        n_rx = ctx[r + 2]
        answers = ctx[r + 3]
        rx_dma[1] = ctx[4]
        rx_dma[2] = n_rx
        tx_dma[0] = ctx[r]
        tx_dma[2] = ctx[r + 1]
        irq_state = disable_irq()  # the frames must start soon after the capture
        rx_dma[3] = ctx[2]
        tx_dma[3] = ctx[3]
        enable_irq(irq_state)
        # ---- its answers, read while the capture still runs
        popped = 1
        if state == 1 or state == 2:
            popped = 0
        good = 1
        ready = 0
        word = 0
        nth = 0
        k = 7  # HOST_IRQ of the first answer: at least a frame of 17 bits and an answer of 11 bits after the start
        if not popped:
            k = 11  # the pop frame has 33 bits
        while nth < answers:
            w = 0
            spin = 0
            while k < n_rx:
                if k + rx_dma[2] < n_rx:  # word k is in memory
                    w = rx[k] & irq_bits
                    if w:
                        break
                    k += 1
                else:
                    spin += 1
                    if spin > 1000000:
                        return -1
            if not w:
                good = 0
                break
            pos = k << 4
            # The next HOST_IRQ is at least the next frame and its answer away, less the gap: 28 bits when a flags
            # frame follows (7 words of 4 bits), 128 bits when a head frame follows.
            k += 7
            if state < 2 and nth == answers - 2:
                k += 25
            while not (w & 2):
                w >>= 2
                pos += 1
            count = 1
            if state < 2 and nth == answers - 1:
                count = 7
            # A captured word holds 4 link bits, each sampled 4 times. The bits are taken at one of the 4 places.
            pos += 2 - 40 * count
            at = pos >> 4
            place = (pos & 3) << 1
            skip = (pos & 15) >> 2
            bits = 0
            have = 0 - skip
            crc = 0xFFFF
            byte = 0
            i = 0
            while i < count:
                while have < 10:
                    w = ((((rx[at] >> place) & ones) * gather) >> 24) & 15
                    at += 1
                    if have < 0:
                        bits = w >> skip
                    else:
                        bits |= w << have
                    have += 4
                if bits & 0x201:
                    good = 0
                byte = (bits >> 1) & 0xFF
                bits >>= 10
                have -= 10
                if count == 7:
                    if i < 4:
                        word |= byte << (i << 3)
                    if i < 6:
                        crc = ((crc << 8) & 0xFFFF) ^ crc_table[(crc >> 8) ^ byte]
                i += 1
            if not good:
                break
            if nth == 0 and not popped:
                if byte == 0x3C:  # refused, so not done: the same round again
                    good = 0
                    popped = 2
                    break
                if byte != 0xA5:
                    return -2
                popped = 1
            elif count == 1:
                if state >= 2:
                    ctx[11] = byte
                elif byte & (8 << engine):
                    ready = 1
                else:
                    break  # nothing there: the head is not needed
            elif crc != 0 or byte != 0xA5:
                good = 0
            nth += 1
        while rx_dma[2]:
            pass
        # ---- the next round
        if not good:
            errors += 1
            ctx[12] = ctx[12] + 1
            if errors > 10:
                return -1
            if popped == 0:
                return -2
            if popped == 1:
                if state == 1:
                    state = 0
                elif state == 2:
                    state = 3
            continue
        errors = 0
        if state >= 2:
            return got
        if ready:
            if ctx[8]:
                out8[got] = word >> 24
            else:
                out[got] = word
            got += 1
            quiet = 0
            state = 1
            if got == want:
                state = 2
        else:
            state = 0
            if timeout == 0:
                state = 3
            elif not quiet:
                quiet = 1
                since = ticks_us()
            elif int(ticks_diff(ticks_us(), since)) > timeout:
                state = 3


@micropython.viper
def _transmit(w: int, k: int, crc: int, ctx: ptr32, data: ptr32) -> int:
    """Put words into a transmit FIFO. Returns how many, -1 for a dead link, -2 for a push with an unclear result.

    The first three parameters are the busiest variables, as in _receive; pass 0."""
    rx_dma = ptr32(ctx[0])
    tx_dma = ptr32(ctx[1])
    rx = ptr32(ctx[4])
    crc_table = ptr16(ctx[5])
    irq_bits = ctx[6]
    want = ctx[7]
    data8 = ptr8(data)
    full_bit = 1 << ctx[9]
    timeout = ctx[10]
    push = ptr16(ctx[17])  # the stream of round 1
    spread = ptr16(ctx[25])
    state = 0
    sent = 0
    errors = 0
    quiet = 0
    since = ticks_us()
    while True:
        if state == 1:  # ---- the word and its CRC go into the push frame
            if ctx[8]:
                w = data8[sent]
            else:
                w = data[sent]
            crc = ctx[26]
            k = 6  # half-words before the data: 7 idle bits and the empty bit, opcode, address (2), length (2)
            while k < 10:
                push[k] = spread[w & 0xFF]
                crc = ((crc << 8) & 0xFFFF) ^ crc_table[(crc >> 8) ^ (w & 0xFF)]
                w >>= 8
                k += 1
            push[10] = spread[crc >> 8]
            push[11] = spread[crc & 0xFF]
        # ---- one exchange
        r = 13 + (state << 2)
        n_rx = ctx[r + 2]
        answers = ctx[r + 3]
        rx_dma[1] = ctx[4]
        rx_dma[2] = n_rx
        tx_dma[0] = ctx[r]
        tx_dma[2] = ctx[r + 1]
        irq_state = disable_irq()  # the frames must start soon after the capture
        rx_dma[3] = ctx[2]
        tx_dma[3] = ctx[3]
        enable_irq(irq_state)
        # ---- its answers, one byte each, read while the capture still runs
        nth = 0
        byte = 0
        k = 7  # HOST_IRQ of the first answer: at least a frame of 17 bits and an answer of 11 bits after the start
        if state == 1:
            k = 24  # the push frame has 89 bits
        while nth < answers:
            w = 0
            spin = 0
            while k < n_rx:
                if k + rx_dma[2] < n_rx:  # word k is in memory
                    w = rx[k] & irq_bits
                    if w:
                        break
                    k += 1
                else:
                    spin += 1
                    if spin > 1000000:
                        return -1
            if not w:
                break
            pos = (k << 4) - 38  # the middle of the first of the 10 bits before HOST_IRQ
            k += 7  # the next frame and its answer
            while not (w & 2):
                w >>= 2
                pos += 1
            byte = 0
            i = 0
            while i < 10:
                byte |= ((rx[pos >> 4] >> ((pos & 15) << 1)) & 1) << i
                pos += 4
                i += 1
            if byte & 0x201:
                break
            byte >>= 1
            if state == 1 and nth == 0:
                if byte != 0xA5:
                    return -2
                sent += 1
            nth += 1
        while rx_dma[2]:
            pass
        # ---- the next round
        if nth < answers:
            if state == 1 and nth == 0:
                return -2
            errors += 1
            ctx[12] = ctx[12] + 1
            if errors > 10:
                return -1
            if state == 1:
                state = 0  # the word is in, only the flags are missing
            continue
        errors = 0
        if state == 2:
            ctx[11] = byte
            return sent
        if state == 1:
            quiet = 0
        if sent == want:
            state = 2
        elif not (byte & full_bit):
            state = 1
        else:
            state = 0
            if timeout == 0:
                state = 2
            elif not quiet:
                quiet = 1
                since = ticks_us()
            elif int(ticks_diff(ticks_us(), since)) > timeout:
                state = 2


# ---- part 6: the chip: load, run control, FIFOs
class GPIHost(Link):
    """The chip behind the link. Engines are numbered as in the datasheet: 0 is E0, 2 is E2."""

    def __init__(self, chip_hz=50_000_000, pins=None):
        if pins is None:
            pins = board_pins()
        table = []
        for n in range(256):  # the CRC of each byte value
            crc = _CRC[n >> 4]
            table.append(((crc << 4) & 0xFFFF) ^ _CRC[(crc >> 12) ^ (n & 15)])
        self._crc_table = array("H", table)
        streams = {}
        push_streams = {}
        for engine in (0, 2):
            streams[engine] = self._streams(engine)
            push_streams[engine] = self._push_streams(engine)
        super().__init__(chip_hz, pins)
        self.retries = 0  # rounds of the two loops that were repeated because an answer was damaged
        self._contexts = {}
        self._push_contexts = {}
        for engine in (0, 2):
            self._contexts[engine] = self._context(engine, streams[engine], _ANSWERS)
            self._push_contexts[engine] = self._context(engine, push_streams[engine], _PUSH_ANSWERS)
            ctx = self._push_contexts[engine][0]
            ctx[_C_SPREAD] = addressof(_SPREAD)
            ctx[_C_HEAD_CRC] = crc16(block_load_frame(ADDR_TX_PUSH + 4 * engine, bytes(4))[:5])

    @staticmethod
    def _streams(engine):
        pop = reg_write_frame(REG_RX_POP, 1 << engine)
        flags = reg_read_frame(REG_RX_POP)
        head = block_read_frame(ADDR_RX_HEAD + 4 * engine, 4)
        overflow = reg_read_frame(REG_OVERFLOW)
        return [_stream(f) for f in ((flags, head), (pop, flags, head), (pop, overflow), (overflow,))]

    @staticmethod
    def _push_streams(engine):
        push = block_load_frame(ADDR_TX_PUSH + 4 * engine, bytes(4))
        flags = reg_read_frame(REG_RX_POP)
        overflow = reg_read_frame(REG_OVERFLOW)
        return [_stream((flags,)), _stream((push, flags), align=True), _stream((overflow,))]

    def _context(self, engine, streams, answers):
        """The context array of a loop for one engine. The streams are kept with it: it holds only their addresses."""
        ctx = array("I", bytes(4 * _C_SIZE))
        ctx[_C_RX_DMA] = addressof(self._rx_dma.registers)
        ctx[_C_TX_DMA] = addressof(self._tx_dma.registers)
        ctx[_C_RX_CTRL] = self._rx_ctrl
        ctx[_C_TX_CTRL] = self._tx_ctrl
        ctx[_C_RX] = addressof(self._rx)
        ctx[_C_CRC] = addressof(self._crc_table)
        ctx[_C_IRQ_BITS] = IRQ_BITS
        ctx[_C_ENGINE] = engine
        for i, words in enumerate(streams):
            at = _C_ROUNDS + 4 * i
            ctx[at] = addressof(words)
            ctx[at + 1] = len(words)
            # 4 link bits per captured word; 7 answer bytes of 10 bits after the last frame; 10 words for old samples
            # and for the start, which waits for the end of a word of 16 bits
            ctx[at + 2] = 4 * len(words) + 18 + 10
            ctx[at + 3] = answers[i]
        return ctx, streams

    def _take(self, engine, out, want, as_bytes, timeout_us, start=None):
        """Receive up to `want` words into `out`; returns the number of words and the overflow flag of the engine."""
        if want < 1:
            raise ValueError("ask for at least one word")
        ctx = self._contexts[engine][0]
        self._prepare(ctx, want, as_bytes, timeout_us)
        if start is not None:
            start()
        got = _receive(0, 0, 0, ctx, out)
        self.retries += ctx[_C_RETRIES]
        if got == -1:
            raise LinkError("no answer from the chip")
        if got == -2:
            raise LinkError("a pop was not confirmed: a word may be missing or repeated")
        return got, bool(ctx[_C_OVERFLOW] & (1 << engine))

    def _prepare(self, ctx, want, as_bytes, timeout_us):
        ctx[_C_WANT] = want
        ctx[_C_BYTES] = as_bytes
        ctx[_C_TIMEOUT] = timeout_us
        ctx[_C_RETRIES] = 0
        self._rx_dma.config(read=self._sm, write=self._rx, count=0, ctrl=self._rx_ctrl)  # leaves the FIFO addresses
        self._tx_dma.config(read=self._tx, write=self._sm, count=0, ctrl=self._tx_ctrl)

    def _give(self, engine, data, as_bytes, timeout_us):
        """Put the elements of `data` into the transmit FIFO; returns how many went in before the time-out."""
        if not len(data):
            return 0
        ctx = self._push_contexts[engine][0]
        self._prepare(ctx, len(data), as_bytes, timeout_us)
        sent = _transmit(0, 0, 0, ctx, data)
        self.retries += ctx[_C_RETRIES]
        if sent == -1:
            raise LinkError("no answer from the chip")
        if sent == -2:
            raise LinkError("a push was not confirmed: a word may be missing or damaged")
        if ctx[_C_OVERFLOW] & (8 << engine):
            raise LinkError("the chip refused words: the program feeds this transmit FIFO from another engine")
        return sent

    def send(self, frame):
        """Send a frame that the chip must answer with A5 (a register write or a block load)."""
        answer = self.exchange(frame)[0]
        if answer != ANSWER_OK:
            raise LinkError("frame refused: 0x%02X %s" % (answer, ANSWER_TEXT.get(answer, "")))

    def reg_write(self, addr, value):
        self.send(reg_write_frame(addr, value))

    def reg_read(self, addr):
        return self.exchange(reg_read_frame(addr))[0]

    def block_load(self, addr, data):
        self.send(block_load_frame(addr, data))

    def block_read(self, addr, n):
        answer = self.exchange(block_read_frame(addr, n))
        if answer[-1] != ANSWER_OK or crc16(answer[:-1]) != 0:
            raise LinkError("block read failed: %s" % answer)
        return answer[:n]

    def stop(self):
        """Stop every block and wait until none is busy. Configuration words for a running block are ignored."""
        self.reg_write(REG_RUN, 0)
        for _ in range(100):
            if not self.reg_read(REG_RUN) and not self.reg_read(REG_BUSY):
                return
        raise LinkError("the engines did not stop")

    def load(self, path):
        """Reset the chip and send every frame of a .hex file of the packer; the last frame starts the engines.

        The reset also empties the FIFOs of the program before. Returns the number of frames."""
        self.reset()
        count = 0
        with open(path) as fh:
            for line in fh:
                line = line.strip()
                if line:
                    count += 1
                    try:
                        self.send(unhexlify(line))
                    except LinkError as exc:
                        raise LinkError("%s, frame %d: %s" % (path, count, exc))
        return count

    def status(self):
        """The status word 0xE50: which blocks run, and per engine the FIFO counts and overflow flags."""
        raw = self.block_read(ADDR_STATUS, 4)
        engines = {}
        for e in (0, 2):
            b = raw[e]
            engines[e] = {"tx": b & 7, "rx": (b >> 3) & 7, "tx_ovf": bool(b & 0x40), "rx_ovf": bool(b & 0x80)}
        return {"run": raw[3] >> 4, "busy": raw[3] & 15, "engines": engines}

    def push(self, engine, word):
        """Put a 32-bit word into the transmit FIFO of an engine. Returns False when the FIFO is full."""
        return self._give(engine, array("I", (word,)), 0, 0) == 1

    def write_words(self, words, engine=0, timeout_ms=100):
        """Put 32-bit words into the transmit FIFO of an engine, as fast as it takes them.

        Returns how many went in: fewer than given when the FIFO stayed full for timeout_ms. The last 4 words are
        still in the FIFO then, so wait before stop() or load()."""
        return self._give(engine, array("I", words), 0, 1000 * timeout_ms)

    def write(self, data, engine=0, timeout_ms=100):
        """Like write_words, for bytes and a program that sends bits 7:0 of a word (uart_tx.pdl does)."""
        return self._give(engine, bytes(data), 1, 1000 * timeout_ms)

    def pop(self, engine):
        """Take a 32-bit word from the receive FIFO of an engine. Returns None when the FIFO is empty."""
        word = array("I", (0,))
        if not self._take(engine, word, 1, 0, 0)[0]:
            return None
        return word[0]

    def read_words(self, n, engine=2, timeout_ms=100, start=None):
        """Up to n words from the receive FIFO of an engine. Ends early when no word comes for timeout_ms.

        `start` is a function to call when everything is ready to receive. Between two calls the FIFO holds 4 words:
        read a continuous stream with one call. Raises LostData when the FIFO overflowed."""
        out = array("I", bytes(4 * n))
        return self._finish(out, self._take(engine, out, n, 0, 1000 * timeout_ms, start))

    def read(self, n, engine=2, timeout_ms=100, start=None):
        """Like read_words, for a program that receives one byte per word in bits 31:24 (uart_rx.pdl does)."""
        out = bytearray(n)
        return bytes(self._finish(out, self._take(engine, out, n, 1, 1000 * timeout_ms, start)))

    def _finish(self, out, result):
        got, overflow = result
        if got < len(out):
            out = out[:got]
        if overflow:
            raise LostData("the receive FIFO overflowed: words are missing among the %d received" % got, out)
        return out

    def record(self, path, n, engine=2, timeout_ms=1000, start=None):
        """Receive up to n bytes as read() does, then write them to a file. Returns the number of bytes.

        The file is written at the end, because writing to flash stops the board for longer than the FIFO lasts."""
        lost = None
        try:
            data = self.read(n, engine, timeout_ms, start)
        except LostData as exc:
            lost = exc
            data = exc.data
        with open(path, "wb") as fh:
            fh.write(data)
        if lost is not None:
            raise lost
        return len(data)

    def record_pins(self, path, samples=4000, rate_hz=1_000_000, start=None):
        """Sample the 20 protocol pins at a fixed rate, then write the changes to a .vcd file for a waveform viewer.

        A sample takes 4 bytes of memory. `start` is a function to call when the recording runs. Returns the sample
        rate in use, which is the system clock divided by a whole number."""
        clock = machine.freq()
        div = min(max((clock + rate_hz // 2) // rate_hz, 1), 65535)
        levels = array("I", bytes(4 * samples))
        base = Pin(self.pins["gpio_base"])
        sampler = rp2.StateMachine(PIO_BLOCK * 4 + 2, _sample_program, freq=clock // div, in_base=base)
        dma = rp2.DMA()
        try:
            ctrl = dma.pack_ctrl(inc_read=False, treq_sel=(PIO_BLOCK << 3) + 4 + 2)
            dma.config(read=sampler, write=levels, count=samples, ctrl=ctrl, trigger=True)
            sampler.active(1)
            if start is not None:
                start()
            while dma.active():
                pass
        finally:
            sampler.active(0)
            dma.close()
        with open(path, "w") as fh:
            self._write_vcd(fh, levels, div, clock)
        return clock / div

    def _write_vcd(self, fh, levels, div, clock):
        signals = []  # mask in a sample, character that stands for the signal
        mask = 0
        fh.write("$timescale 1 ns $end\n$scope module gpihost $end\n")
        for name, count in (("ui_in", 6), ("uo_out", 6), ("uio", 8)):  # the rest of ui_in and uo_out is the host link
            for i in range(count):
                bit = 1 << (self.pins[name][i] - self.pins["gpio_base"])
                char = chr(33 + len(signals))
                signals.append((bit, char))
                mask |= bit
                fh.write("$var wire 1 %s %s%d $end\n" % (char, name, i))
        fh.write("$upscope $end\n$enddefinitions $end\n")
        before = ~levels[0]
        for k in range(len(levels)):
            changed = (levels[k] ^ before) & mask
            if changed:
                fh.write("#%d\n" % (k * div * 1_000_000_000 // clock))
                for bit, char in signals:
                    if changed & bit:
                        if levels[k] & bit:
                            fh.write("1%s\n" % char)
                        else:
                            fh.write("0%s\n" % char)
                before = levels[k]
        fh.write("#%d\n" % (len(levels) * div * 1_000_000_000 // clock))
