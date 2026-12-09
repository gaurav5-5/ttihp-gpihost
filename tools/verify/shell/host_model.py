#!/usr/bin/env python3
"""host_model.py - host side of the 4-pin host link, as a pin-trace generator and checker.

Written against `host_link.v` (header comment and the RTL). Time unit: project clock cycles.
Pins driven by the host: FRM (active low) and DIN. The chip drives DOUT and IRQ.

Frame on the pins (N = divider = clocks per bit, host and chip must agree):
  t = 0        FRM falls, DIN idle 0
  t = N        first data bit (LSB first within each byte), one bit every N clocks
  after the last bit of the last byte, FRM rises (the chip drops a byte whose last bit it samples with FRM high: FRM must
  stay low for at least N//2 + 1 clocks of the last bit; this model holds the full N; a frame may start only after FRM was
  high for max(N, 4) clocks)
  chip answer  after the frame: DOUT idle slot, 8 bits LSB first, trail slot; IRQ pulses one clock
               at the end, 11 bit slots after the chip enters its response state (first slot
               starts on the chip's free-running bit tick, 1..N clocks after entry)

Frame bytes:
  REG_WRITE   01 addr data
  REG_READ    02 addr
  BLOCK_LOAD  10 addr_lo addr_hi len_lo len_hi data[len] crc_hi crc_lo
              CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, MSB first) over every byte before the CRC.
"""
import os
import sys

OP_WRITE, OP_READ, OP_LOAD = 0x01, 0x02, 0x10
RESP_OK, RESP_CRC, RESP_BAD = 0xA5, 0x3C, 0xF0


def crc16_ccitt_false(data, init=0xFFFF):
    crc = init
    for b in data:
        crc ^= (b & 0xFF) << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


def reg_write_frame(addr, data):
    return bytes([OP_WRITE, addr & 0xFF, data & 0xFF])


def reg_read_frame(addr):
    return bytes([OP_READ, addr & 0xFF])


def block_load_frame(addr, payload):
    if not 0 <= addr <= 0xFFFF or len(payload) > 0xFFFF:
        raise ValueError("address or length does not fit 16 bits")
    hdr = bytes([OP_LOAD, addr & 0xFF, addr >> 8, len(payload) & 0xFF, len(payload) >> 8])
    body = hdr + bytes(payload)
    crc = crc16_ccitt_false(body)
    return body + bytes([crc >> 8, crc & 0xFF])


def gen_trace(frame, n, t0=0):
    """Return (events, t_end). events = [(t, frm, din)] listing every change, sorted by t.
    t_end is the clock at which FRM rises (the frame's last bit has been held for N clocks)."""
    if n < 1:
        raise ValueError("divider must be >= 1")
    bits = []
    for byte in frame:
        for i in range(8):
            bits.append((byte >> i) & 1)
    ev = [(t0, 0, 0)]
    frm, din = 0, 0
    t = t0 + n                       # one idle bit period after FRM falls
    for b in bits:
        if b != din:
            ev.append((t, frm, b))
            din = b
        t += n
    ev.append((t, 1, din))           # FRM rises when the last bit has had its N clocks
    ev.append((t + 1, 1, 0))         # DIN back to idle 0
    return ev, t


def check_trace(events, n):
    """Decode a host trace back into bytes by sampling mid-bit. Returns bytes. Raises on bad framing."""
    t_fall = None
    last = (1, 0)
    changes = []
    for (t, frm, din) in events:
        changes.append((t, frm, din))
    for (t, frm, din) in changes:
        if frm == 0 and t_fall is None:
            t_fall = t
    if t_fall is None:
        raise ValueError("no FRM fall")
    t_rise = next(t for (t, frm, din) in changes if frm == 1 and t > t_fall)
    nbits = (t_rise - t_fall - n) // n
    if (t_rise - t_fall - n) % n or nbits % 8:
        raise ValueError("frame length is not a whole number of bytes of N clocks")

    def din_at(tt):
        v = 0
        for (t, frm, d) in changes:
            if t <= tt:
                v = d
            else:
                break
        return v
    out = []
    for k in range(nbits // 8):
        v = 0
        for i in range(8):
            tm = t_fall + n + (k * 8 + i) * n + n // 2
            v |= din_at(tm) << i
        out.append(v)
    return bytes(out)


def frame_bit_periods(nbytes):
    """Bit periods from FRM fall to the end of the last bit: 1 idle + 8 per byte."""
    return 1 + 8 * nbytes


def load_cycles_model(nbytes, n):
    """Model of clocks from FRM fall to the IRQ pulse: frame (1 + 8 B bit periods) plus the response
    (11 slots, the first one 1..N clocks after entry; the chip enters the answer at the middle of the last bit,
    so about N/2 earlier than the end of the frame). Returns (low, high) bounds in clocks; the RTL
    co-simulation (run_cosim.sh) must land inside them."""
    base = frame_bit_periods(nbytes) * n
    return base + 9 * n, base + 12 * n + 8


def load_report(payload_bits, n, clk_mhz=(10, 25, 50)):
    payload_bytes = payload_bits // 8
    nbytes = 1 + 4 + payload_bytes + 2          # opcode + header + data + CRC
    lo, hi = load_cycles_model(nbytes, n)
    return {
        "payload_bits": payload_bits, "N": n, "frame_bytes": nbytes,
        "frame_clocks": frame_bit_periods(nbytes) * n, "irq_low": lo, "irq_high": hi,
        "efficiency": payload_bits / (8 * nbytes),
        "bit_rate_per_clk": payload_bits / ((lo + hi) / 2),
        "ms": {f: ((lo + hi) / 2) / (f * 1e3) for f in clk_mhz},
    }


def write_trace(path, events):
    with open(path, "w") as f:
        for (t, frm, din) in events:
            f.write("%d %d %d\n" % (t, frm, din))


def prbs_payload(nbytes, seed=1):
    x = seed & 0xFFFFFFFF or 1
    out = bytearray()
    for _ in range(nbytes):
        x ^= (x << 13) & 0xFFFFFFFF
        x ^= x >> 17
        x ^= (x << 5) & 0xFFFFFFFF
        out.append(x & 0xFF)
    return bytes(out)


def main(outdir):
    os.makedirs(outdir, exist_ok=True)
    cases = []
    for bits in (16 * 1024, 64 * 1024):
        for n in (1, 4, 16):
            payload = prbs_payload(bits // 8, seed=bits + n)
            name = "load%dk_n%d" % (bits // 1024, n)
            # frame 1 sets the divider (host talks at the reset divider 4), frame 2 is the load at N
            ev1, t1 = gen_trace(reg_write_frame(0x00, n), 4, t0=64)
            gap = 16 * n + 64                # outlast the answer to frame 1, which runs at the new divider
            t_load = t1 + gap
            frame = block_load_frame(0x0000, payload)
            ev2, t2 = gen_trace(frame, n, t0=t_load)
            events = ev1 + ev2
            write_trace(os.path.join(outdir, name + ".trace"), events)
            with open(os.path.join(outdir, name + ".mem"), "w") as f:
                f.write("\n".join("%02x" % b for b in payload) + "\n")
            with open(os.path.join(outdir, name + ".cfg"), "w") as f:
                f.write("%d %d %d %d %d\n" % (n, len(payload), t_load, t1, 64))
            cases.append((name, n, len(payload)))
    # short loads for the sampling-margin sweep (run_margin.sh)
    margin = []
    for n in (1, 2, 3, 4, 5, 8, 16, 32):
        payload = prbs_payload(24, seed=900 + n)
        name = "margin_n%d" % n
        ev1, t1 = gen_trace(reg_write_frame(0x00, n), 4, t0=64)
        t_load = t1 + 16 * n + 64
        ev2, t2 = gen_trace(block_load_frame(0x0000, payload), n, t0=t_load)
        write_trace(os.path.join(outdir, name + ".trace"), ev1 + ev2)
        with open(os.path.join(outdir, name + ".mem"), "w") as f:
            f.write("\n".join("%02x" % b for b in payload) + "\n")
        with open(os.path.join(outdir, name + ".cfg"), "w") as f:
            f.write("%d %d %d %d %d\n" % (n, len(payload), t_load, t1, 64))
        margin.append((name, n, len(payload)))
    with open(os.path.join(outdir, "cases.txt"), "w") as f:
        for c in cases:
            f.write("%s %d %d\n" % c)
    with open(os.path.join(outdir, "margin_cases.txt"), "w") as f:
        for c in margin:
            f.write("%s %d %d\n" % c)
    return cases


if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "traces")
    for c in main(out):
        print(c)
