# SPDX-License-Identifier: Apache-2.0
"""Host link driver and trace player for the cocotb tests of the GPIHost chip top (tt_um_gaurav5_5_gpihost).

Pins only: nothing here reads a signal inside the design, so the same code runs on the RTL and on the gate-level
netlist.

Part 1  Host: sends frames on HOST_FRM_N / HOST_DIN (ui_in[6], ui_in[7]) and decodes the answer from HOST_DOUT
        (uo_out[6]) and HOST_IRQ (uo_out[7]).
Part 2  trace files. Two kinds:
        smoke traces (test/smoke.trace, test/smoke_e0.trace): one frame per line, "<byte count> <bytes in hex>".
        path traces (test/paths_*.trace, written by tools/verify/top/make_path_traces.py): the same frame lines, and
        one directive per line (a line that starts with "#" is a comment):
          reset                       hard reset (rst_n low), then the host divider is set to 2
          <n> <hex bytes>             a frame; the chip must answer 0xA5
          wait <clocks>               let the chip run
          pins <ui_in[5:0]> <uio_in>  drive the input pins, both in hex (ui_in[7:6] belong to the host link)
          rd <addr> <value>           REG_READ of register addr; the answer must be value (hex)
          blk <byte addr> <n> <hex>   BLOCK_READ of n bytes from the byte address; the n data bytes must be the hex
                                      bytes, and the CRC and the final 0xA5 of the answer must be right
          chk <uo_out[5:0]> <uio_out> <uio_oe>   all three ports now, in hex (every bit must be 0 or 1, none unknown)
          poll <addr> <mask> <value>  REG_READ of register addr, up to 8 times, until (answer and mask) is value (hex)
          irq <0|1>                   HOST_IRQ must have this level for 16 clocks, with the host link idle
        Frame lines of an old trace parse as before. A path trace starts with "reset".
"""

import os

import cocotb
from cocotb.triggers import FallingEdge, RisingEdge, Timer

FRM_N = 6  # ui_in bit
DIN = 7  # ui_in bit
IRQ = 7  # uo_out bit
DOUT = 6  # uo_out bit
ACK = 0xA5  # answer to an accepted frame
CRC_SEED = 0xFFFF


def bit(sig, i):
    """Bit i of an 8-bit port as '0', '1', 'x' or 'z' (the string form is MSB first)."""
    s = str(sig.value)
    return s[len(s) - 1 - i].lower()


def bits8(sig):
    return str(sig.value).lower()


def crc16(data):
    """CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, no reflection, no final xor), as the host link answers."""
    crc = CRC_SEED
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc


# ---- part 1: host link driver
class Host:
    def __init__(self, dut):
        self.dut = dut
        self.ui = 1 << FRM_N  # HOST_FRM_N idle high

    def drive(self):
        self.dut.ui_in.value = self.ui

    def set(self, pos, val):
        if val:
            self.ui |= 1 << pos
        else:
            self.ui &= ~(1 << pos)
        self.drive()

    def set_pins(self, ui6):
        """Drive ui_in[5:0]; the host link bits stay as they are."""
        self.ui = (self.ui & 0xC0) | (ui6 & 0x3F)
        self.drive()

    async def exchange(self, frame, div, irq_wait):
        """Send one frame. Return the list of HOST_DOUT samples (one per falling clock edge) up to the sample at
        which HOST_IRQ is high, or None if HOST_IRQ did not rise within irq_wait clocks after the frame."""
        dut = self.dut
        dout = []

        async def tick():
            await FallingEdge(dut.clk)
            dout.append(bit(dut.uo_out, DOUT))

        await tick()
        self.set(FRM_N, 0)
        self.set(DIN, 0)
        for _ in range(div):
            await tick()
        for byte in frame:
            for i in range(8):
                self.set(DIN, (byte >> i) & 1)
                for _ in range(div):
                    await tick()
        self.set(FRM_N, 1)
        self.set(DIN, 0)
        for _ in range(irq_wait):
            await tick()
            if bit(dut.uo_out, IRQ) == "1":
                return dout
        return None

    @staticmethod
    def decode(dout, nbytes, div):
        """The last nbytes answer bytes in dout, first to last, or None if a sample was not 0 or 1.

        Outputs change at rising clock edges and are sampled at falling edges. An answer byte takes 10 bit slots of
        div clocks (a 0, the 8 data bits LSB first, a 0). The answer bytes follow each other, and HOST_IRQ rises one
        slot after the trailing slot of the last byte. So data bit j of the byte that is m bytes before the last one
        is the HOST_DOUT sample (10 * m + 9 - j) * div samples before the HOST_IRQ sample.
        """
        last = len(dout) - 1
        out = []
        for m in range(nbytes - 1, -1, -1):
            value = 0
            for j in range(8):
                k = last - (10 * m + 9 - j) * div + div // 2
                if k < 0 or dout[k] not in "01":
                    return None
                value |= int(dout[k]) << j
            out.append(value)
        return out

    async def send(self, frame, div, irq_wait):
        """Send one frame. Return the last answer byte on HOST_DOUT, or None if HOST_IRQ did not rise within irq_wait
        clocks after the frame (-1 if a sample of the answer was unknown)."""
        dout = await self.exchange(frame, div, irq_wait)
        if dout is None:
            return None
        got = self.decode(dout, 1, div)
        if got is None:
            return -1
        return got[0]

    async def read(self, frame, nbytes, div, irq_wait):
        """Send a read frame. Return the last nbytes answer bytes (first to last), or None."""
        dout = await self.exchange(frame, div, irq_wait)
        if dout is None:
            return None
        return self.decode(dout, nbytes, div)


# ---- part 2: trace files
def read_trace(path):
    frames = []
    with open(path) as fh:
        for line in fh:
            parts = line.split()
            if not parts or parts[0].startswith("#"):
                continue
            n = int(parts[0])
            data = [int(x, 16) for x in parts[1 : 1 + n]]
            assert len(data) == n, "bad trace line: " + line
            frames.append(data)
    return frames


# ---- part 3: path traces
DIV = 2  # host bit divider of every frame after the reset (the chip comes up at 4)
GAP = 24  # clocks between two frames
BOOT_DIV = 4  # divider of the chip after a reset


def parse_path_trace(path):
    """The steps of a path trace as tuples (kind, fields...); the first field of a step is its kind."""
    steps = []
    with open(path) as fh:
        for no, line in enumerate(fh, 1):
            parts = line.split()
            if not parts or parts[0].startswith("#"):
                continue
            key = parts[0]
            if key == "reset":
                steps.append(("reset",))
            elif key == "wait":
                steps.append(("wait", int(parts[1])))
            elif key == "pins":
                steps.append(("pins", int(parts[1], 16), int(parts[2], 16)))
            elif key == "rd":
                steps.append(("rd", int(parts[1], 16), int(parts[2], 16)))
            elif key == "blk":
                n = int(parts[2])
                want = [int(x, 16) for x in parts[3:]]
                assert len(want) == n, "%s line %d: bad blk line" % (path, no)
                steps.append(("blk", int(parts[1], 16), n, want))
            elif key == "chk":
                steps.append(("chk", int(parts[1], 16), int(parts[2], 16), int(parts[3], 16)))
            elif key == "poll":
                steps.append(("poll", int(parts[1], 16), int(parts[2], 16), int(parts[3], 16)))
            elif key == "irq":
                steps.append(("irq", int(parts[1])))
            else:
                n = int(key)
                data = [int(x, 16) for x in parts[1 : 1 + n]]
                assert len(data) == n, "%s line %d: bad frame line" % (path, no)
                steps.append(("frame", data))
    assert steps and steps[0][0] == "reset", path + " does not start with reset"
    return steps


async def clocks(dut, n):
    for _ in range(n):
        await RisingEdge(dut.clk)


async def hard_reset(dut, host):
    """Start the clock, drive every input to 0 (host link idle), reset the chip and set the host divider to DIV.
    The clock of an earlier test is gone: cocotb ends the tasks a test started."""
    from cocotb.clock import Clock

    dut.ena.value = 1
    dut.uio_in.value = 0
    host.ui = 1 << FRM_N
    host.drive()
    cocotb.start_soon(Clock(dut.clk, 20, unit="ns").start(start_high=False))
    dut.rst_n.value = 0
    await clocks(dut, 4)
    await Timer(3, unit="ns")
    dut.rst_n.value = 1
    await clocks(dut, 6)
    # the answer to a divider write comes at the new divider, so only its end (HOST_IRQ) is checked here
    ans = await host.send([0x01, 0x00, DIV], div=BOOT_DIV, irq_wait=1000)
    await clocks(dut, 8)
    return ans is not None


def port_bits(sig, n):
    """Value of the low n bits of a port, or None if one of them is not 0 or 1."""
    text = str(sig.value).lower()
    value = 0
    for i in range(n):
        c = text[len(text) - 1 - i]
        if c not in "01":
            return None
        value |= int(c) << i
    return value


async def play_path_trace(dut, path):
    """Play a path trace on the pins of the chip. Returns the list of failed checks (empty on success)."""
    errors = []
    checks = 0

    def check(ok, msg):
        nonlocal checks
        checks += 1
        if ok:
            dut._log.info("PASS " + msg)
        else:
            dut._log.error("FAIL " + msg)
            errors.append(msg)

    host = Host(dut)
    for step in parse_path_trace(path):
        kind = step[0]
        if kind == "reset":
            check(await hard_reset(dut, host), "reset: divider write answered with HOST_IRQ")
        elif kind == "wait":
            await clocks(dut, step[1])
        elif kind == "pins":
            host.set_pins(step[1])
            dut.uio_in.value = step[2]
        elif kind == "frame":
            ans = await host.send(step[1], div=DIV, irq_wait=4000)
            check(ans == ACK, "frame %s answered 0x%s" % (" ".join("%02x" % b for b in step[1][:6]),
                                                           "none" if ans is None else "%02X" % (ans & 0xFF)))
            await clocks(dut, GAP)
        elif kind == "rd":
            got = await host.read([0x02, step[1]], 1, div=DIV, irq_wait=4000)
            check(got == [step[2]], "REG_READ 0x%02x: got %s, expected %02x" % (
                step[1], "none" if got is None else "%02x" % got[0], step[2]))
            await clocks(dut, GAP)
        elif kind == "blk":
            addr, n, want = step[1], step[2], step[3]
            frame = [0x11, addr & 0xFF, addr >> 8, n & 0xFF, n >> 8]
            crc = crc16(frame)
            frame += [crc >> 8, crc & 0xFF]
            got = await host.read(frame, n + 3, div=DIV, irq_wait=4000)
            if got is None:
                check(False, "BLOCK_READ 0x%04x: no usable answer" % addr)
            else:
                crc = crc16(got[:n])
                check(got[:n] == want and got[n:] == [crc >> 8, crc & 0xFF, ACK],
                      "BLOCK_READ 0x%04x (%d bytes): got %s, expected %s, then CRC and A5" % (
                          addr, n, " ".join("%02x" % b for b in got[:n]), " ".join("%02x" % b for b in want)))
            await clocks(dut, GAP)
        elif kind == "poll":
            seen = []
            while len(seen) < 8 and (not seen or seen[-1] is None or (seen[-1] & step[2]) != step[3]):
                got = await host.read([0x02, step[1]], 1, div=DIV, irq_wait=4000)
                seen.append(None if got is None else got[0])
                await clocks(dut, GAP)
            check(seen[-1] is not None and (seen[-1] & step[2]) == step[3], "REG_READ 0x%02x polled: got %s, expected %02x under mask %02x" % (
                step[1], " ".join("none" if v is None else "%02x" % v for v in seen), step[3], step[2]))
        elif kind == "irq":
            got = ""
            for _ in range(16):
                await FallingEdge(dut.clk)
                got += bit(dut.uo_out, IRQ)
            check(got == str(step[1]) * 16, "HOST_IRQ while idle: got %s, expected %d in every clock" % (got, step[1]))
        else:
            await FallingEdge(dut.clk)
            got = (port_bits(dut.uo_out, 6), port_bits(dut.uio_out, 8), port_bits(dut.uio_oe, 8))
            want = step[1:]
            check(got == want, "pins uo_out[5:0], uio_out, uio_oe: got %s, expected %s" % (
                " ".join("??" if v is None else "%02x" % v for v in got), " ".join("%02x" % v for v in want)))
    dut._log.info("%d checks in %s, %d failed" % (checks, os.path.basename(path), len(errors)))
    return errors
