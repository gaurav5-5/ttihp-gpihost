# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0
"""Smoke test of the GPIHost chip top (tt_um_gaurav5_5_gpihost), driven only through the Tiny Tapeout pins.

Stages:
  1. power-on pad safety: with the clock stopped and reset low, every output and output enable is 0
  2. reset release, host link clock divider set to 2 (REG_WRITE 0x00 = 0x02, sent at the reset divider of 4)
  3. program load: the frames of smoke.trace (E0 and E2 programs, a LUT block design, pin matrix, pipe, run), each
     answered with HOST_IRQ and the byte 0xA5 on HOST_DOUT
  4. E2 toggles O8 (uo_out[0]) every clock
  5. the LUT block passes P0 (uio_in[0]) to O9 (uo_out[1]) through one flip-flop
  6. host link status clean and a word crossed the E0 -> E2 pipe (internal signals; RTL only)
  7. E0 as a UART transmitter: the frames of smoke_e0.trace stop every block, load the program, write bytes into the
     E0 TX FIFO and start E0; the bytes are decoded from O10 (uo_out[2])

smoke.trace, smoke_e0.trace: one frame per line, "<byte count> <bytes in hex, in send order>". Each byte is sent LSB
first, one bit per DIV clocks on HOST_DIN (ui_in[7]) while HOST_FRM_N (ui_in[6]) is low; the chip pulses HOST_IRQ
(uo_out[7]) when its response ends. A line that starts with "#" is a comment; the first line of smoke_e0.trace is
"# uart clocks_per_bit=<n> bytes=<hex> ...", what stage 7 expects on the pin.
"""

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge, Timer

TRACE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "smoke.trace")
TRACE_E0 = os.path.join(os.path.dirname(os.path.abspath(__file__)), "smoke_e0.trace")
GATES = os.environ.get("GATES", "no") == "yes"
FRM_N = 6  # ui_in bit
DIN = 7  # ui_in bit
IRQ = 7  # uo_out bit
DOUT = 6  # uo_out bit
ACK = 0xA5  # answer to an accepted frame
E2_PIN = 0  # uo_out bit driven by E2
BX_PIN = 1  # uo_out bit driven by the LUT block
E0_PIN = 2  # uo_out bit driven by E0 in stage 7 (UART TX line)


def bit(sig, i):
    """Bit i of an 8-bit port as '0', '1', 'x' or 'z' (the string form is MSB first)."""
    s = str(sig.value)
    return s[len(s) - 1 - i].lower()


def bits8(sig):
    return str(sig.value).lower()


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

    async def send(self, frame, div, irq_wait):
        """Send one frame. Return the last answer byte on HOST_DOUT, or None if HOST_IRQ did not rise within irq_wait
        clocks after the frame.

        Outputs are sampled at falling clock edges (they change at rising edges). An answer byte takes 10 bit slots of
        div clocks (a 0, the 8 data bits LSB first, a 0), and HOST_IRQ rises one slot after the last byte's trailing
        slot, so the last byte's data bit j is the HOST_DOUT sample (9 - j) * div samples before the HOST_IRQ sample.
        """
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
                last = len(dout) - 1
                value = 0
                for j in range(8):
                    k = last - (9 - j) * div + div // 2
                    if k < 0 or dout[k] not in "01":
                        return -1
                    value |= int(dout[k]) << j
                return value
        return None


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


def read_uart_expect(path):
    """(clocks per bit, bytes) from the "# uart clocks_per_bit=<n> bytes=<hex> ..." line of a trace file."""
    with open(path) as fh:
        for line in fh:
            parts = line.split()
            if len(parts) >= 4 and parts[0] == "#" and parts[1] == "uart":
                assert parts[2].startswith("clocks_per_bit=") and parts[3].startswith("bytes="), "bad line: " + line
                first = parts[3][len("bytes="):]
                return int(parts[2][len("clocks_per_bit="):]), [int(x, 16) for x in [first] + parts[4:]]
    raise AssertionError("no '# uart' line in " + path)


def uart_decode(samples, nbit):
    """Bytes of an 8N1, LSB-first UART line sampled once per clock ('0', '1', 'x' or 'z' per sample).

    Decoding starts at the first '1' (the line is 0 while the engine is stopped). A byte is a 1 -> 0 change, then 8
    data bits and a stop bit of nbit clocks each, every bit read in its middle. Returns (bytes, problems).
    """
    out = []
    problems = []
    i = 0
    while i < len(samples) and samples[i] != "1":
        i += 1
    while True:
        while i < len(samples) and samples[i] == "1":
            i += 1
        if i + 10 * nbit > len(samples):
            break
        mid = [samples[i + k * nbit + nbit // 2] for k in range(10)]
        if any(c not in "01" for c in mid):
            problems.append("unknown level in the byte that starts at sample %d: %s" % (i, "".join(mid)))
            break
        if mid[0] != "0" or mid[9] != "1":
            problems.append("framing error in the byte that starts at sample %d: %s" % (i, "".join(mid)))
            break
        out.append(sum(int(mid[1 + j]) << j for j in range(8)))
        i += 9 * nbit + nbit // 2
    return out, problems


# ---- part 2: the test
@cocotb.test()
async def test_smoke(dut):
    errors = []

    def check(ok, msg):
        if ok:
            dut._log.info("PASS " + msg)
        else:
            dut._log.error("FAIL " + msg)
            errors.append(msg)

    host = Host(dut)

    # Stage 1: power-on pad safety with the clock stopped. Reset goes from unknown to 0 at 1 ns (the falling edge is
    # what fires the asynchronous reset of the simulation models); no clock edge before 10 ns.
    dut.clk.value = 0
    dut.ena.value = 1
    dut.uio_in.value = 0
    host.drive()
    await Timer(1, unit="ns")
    dut.rst_n.value = 0
    for t in (1, 7):
        await Timer(t, unit="ns")
        oe, uio, uo = bits8(dut.uio_oe), bits8(dut.uio_out), bits8(dut.uo_out)
        check(
            oe == "00000000" and uio == "00000000" and uo == "00000000",
            "stopped-clock power-on safety: uio_oe=%s uio_out=%s uo_out=%s (all 0 expected)" % (oe, uio, uo),
        )

    # Stage 2: clock (50 MHz), reset release, divider 4 -> 2
    cocotb.start_soon(Clock(dut.clk, 20, unit="ns").start(start_high=False))
    for _ in range(4):
        await RisingEdge(dut.clk)
    await Timer(3, unit="ns")
    dut.rst_n.value = 1
    for _ in range(6):
        await RisingEdge(dut.clk)
    ans = await host.send([0x01, 0x00, 0x02], div=4, irq_wait=1000)
    check(ans is not None, "REG_WRITE(0x00, 0x02) answered with HOST_IRQ")
    for _ in range(8):
        await RisingEdge(dut.clk)

    # Stage 3: program load
    frames = read_trace(TRACE)
    answered = 0
    acked = 0
    for n, fr in enumerate(frames):
        ans = await host.send(fr, div=2, irq_wait=4000)
        if ans is not None:
            answered += 1
        if ans == ACK:
            acked += 1
        else:
            dut._log.error("frame %d (%d bytes) answer %s, expected 0xA5" % (n, len(fr), "none" if ans is None else "0x%02X" % ans))
        for _ in range(4 + 120):
            await RisingEdge(dut.clk)
    check(answered == len(frames), "%d of %d program frames answered with HOST_IRQ" % (answered, len(frames)))
    check(acked == len(frames), "%d of %d program frames answered 0xA5 on HOST_DOUT" % (acked, len(frames)))

    # Stage 4: E2 toggles O8 every clock
    await RisingEdge(dut.clk)
    await Timer(1, unit="ns")
    prev = bit(dut.uo_out, E2_PIN)
    toggles = 0
    for _ in range(16):
        await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        cur = bit(dut.uo_out, E2_PIN)
        if cur in "01" and prev in "01" and cur != prev:
            toggles += 1
        prev = cur
    check(toggles == 16, "E2 toggles uo_out[0] every clock: %d of 16 clocks" % toggles)

    # Stage 5: LUT block passes uio_in[0] to uo_out[1]
    uio_in = 0
    matched = 0
    for _ in range(8):
        await FallingEdge(dut.clk)
        uio_in ^= 1
        dut.uio_in.value = uio_in
        for _ in range(4):
            await RisingEdge(dut.clk)
        await Timer(1, unit="ns")
        if bit(dut.uo_out, BX_PIN) == str(uio_in):
            matched += 1
    check(matched == 8, "LUT block output uo_out[1] follows uio_in[0]: %d of 8 changes" % matched)

    # Stage 6: internal state, RTL only (the gate-level netlist has no such signals)
    if GATES:
        dut._log.warning(
            "SKIPPED at gate level: host link status bits and the E0 -> E2 pipe word are internal signals that do "
            "not exist in the netlist; stages 1 to 5 above and stage 7 below are the gate-level checks"
        )
    else:
        top = dut.user_project
        crc_err = str(top.u_link.crc_err.value)
        last_ok = str(top.u_link.last_ok.value)
        check(crc_err == "0" and last_ok == "1", "host link status: crc_err=%s last_ok=%s" % (crc_err, last_ok))
        rx_cnt = top.u_fifos.rx_cnt.value
        tx_sr = top.u_e2.u_core.tx_sr.value
        e0_rx = int(rx_cnt) & 0x7 if rx_cnt.is_resolvable else -1
        e2_tx = int(tx_sr) if tx_sr.is_resolvable else -1
        check(
            e0_rx > 0 and e2_tx >= 0 and (e2_tx & 0xF) == 0xF,
            "E0 -> pipe -> E2 stream: E0 RX count %d, E2 TX shift register %s (low nibble F expected)"
            % (e0_rx, str(tx_sr)),
        )

    # Stage 7: E0 as a UART transmitter, seen on the pins only. The line is recorded from the last frame (the one
    # that starts E0) on: the first byte leaves while the chip still answers that frame.
    nbit, want = read_uart_expect(TRACE_E0)
    frames = read_trace(TRACE_E0)
    line = []
    recording = True

    async def record():
        while recording:
            await FallingEdge(dut.clk)
            line.append(bit(dut.uo_out, E0_PIN))

    acked = 0
    for n, fr in enumerate(frames):
        if n == len(frames) - 1:
            cocotb.start_soon(record())
        ans = await host.send(fr, div=2, irq_wait=4000)
        if ans == ACK:
            acked += 1
        else:
            dut._log.error("E0 stage frame %d (%d bytes) answer %s, expected 0xA5" % (n, len(fr), "none" if ans is None else "0x%02X" % ans))
        if n < len(frames) - 1:
            for _ in range(4 + 120):
                await RisingEdge(dut.clk)
    check(acked == len(frames), "%d of %d E0 stage frames answered 0xA5 on HOST_DOUT" % (acked, len(frames)))
    for _ in range((len(want) + 2) * 10 * nbit):
        await RisingEdge(dut.clk)
    recording = False
    got, problems = uart_decode(line, nbit)
    dut._log.info("uo_out[2], one sample per clock from the start of the last frame: " + "".join(line))
    check(
        got == want and not problems,
        "E0 sends %s on uo_out[2] as UART, %d clocks per bit: decoded %s%s"
        % (" ".join("%02X" % b for b in want), nbit, " ".join("%02X" % b for b in got) or "nothing",
           "; " + "; ".join(problems) if problems else ""),
    )

    assert not errors, "%d check(s) failed: %s" % (len(errors), "; ".join(errors))
