"""UART reference model (8N1 and 9-bit with address/data mark).

Waveform: single pin "tx", idle high. Frame = start bit (0), data_bits
(LSB first), one stop bit (1). No parity (the "N" in 8N1). 9-bit mode sets
the 9th bit as an address/data mark: 1 = address frame, 0 = data frame.

Time: integer ns in events. Bit timing uses exact Fractions internally;
emitted timestamps are rounded half-up to integer ns. `baud_error` injects
a relative error into the *actual* bit period while the checker keeps using
the nominal `bit_period_ns` - use it to test tolerance, e.g. +/-2%.

Rounding note: bit boundaries land on exact integer ns when the bit period
in ns is an integer; otherwise Fraction accumulation + half-up rounding is
used, which keeps long frames from drifting more than 1 ns per bit.
"""

from dataclasses import dataclass, field
from fractions import Fraction

from waveutil import as_sampler, frac, rnd

PIN = "tx"


@dataclass
class UartFrame:
    data: int
    is_address: bool
    start_ns: int
    stop_ok: bool
    data_bits: int


@dataclass
class UartViolation:
    t_ns: int
    kind: str          # 'framing_error' | 'break'
    detail: str = ""


@dataclass
class UartResult:
    frames: list = field(default_factory=list)
    violations: list = field(default_factory=list)

    @property
    def ok(self):
        return not self.violations and all(f.stop_ok for f in self.frames)

    @property
    def bytes(self):
        return [f.data for f in self.frames]

    @property
    def data(self):
        return [f.data for f in self.frames if not f.is_address]

    @property
    def addresses(self):
        return [f.data for f in self.frames if f.is_address]


def bit_period_from_baud(baud):
    """Exact bit period in ns as a Fraction from a baud rate."""
    return Fraction(10**9, int(baud)) if float(baud).is_integer() else Fraction(10**9) / frac(baud)


def _payload_items(payload, data_bits):
    """Normalize payload items to (raw:int, is_address:bool).

    For data_bits=8: items are ints 0..255.
    For data_bits=9: items are ints 0..511 (bit 8 = address mark) OR
    tuples (value8, is_address) with value8 in 0..255.
    """
    items = []
    for item in payload:
        if data_bits == 9:
            if isinstance(item, tuple):
                value, is_addr = item
                if not 0 <= value <= 0xFF:
                    raise ValueError(f"9-bit data byte {value} out of range")
                raw = (value & 0xFF) | (0x100 if is_addr else 0)
                items.append((raw, bool(is_addr)))
            else:
                if not 0 <= item <= 0x1FF:
                    raise ValueError(f"9-bit word {item} out of range")
                items.append((int(item), bool(item & 0x100)))
        else:
            if isinstance(item, tuple):
                raise ValueError("(value, is_address) tuples are only valid for data_bits=9")
            if not 0 <= item < 256:
                raise ValueError(f"byte {item} out of range")
            items.append((int(item), False))
    return items


def gen_uart(payload, *, data_bits=8, baud=None, bit_period_ns=None,
             baud_error=0.0, idle_ns=2000, gap_ns=None, start_ns=0):
    """Generate a UART TX waveform.

    payload: iterable of ints, or (int, is_address) tuples in 9-bit mode.
    Exactly one of baud / bit_period_ns must be given. bit_period_ns may be
    int/float/Fraction. baud_error: relative error applied to the actual
    bit period (e.g. 0.02 = +2%) - for exercising checker tolerance.
    gap_ns: idle time between frames (default: 2 bit periods).
    Emits events on pin "tx".
    """
    if (baud is None) == (bit_period_ns is None):
        raise ValueError("give exactly one of baud= or bit_period_ns=")
    nominal = bit_period_from_baud(baud) if baud is not None else frac(bit_period_ns)
    actual = nominal * (1 + frac(baud_error))
    if gap_ns is None:
        gap_ns = 2 * nominal
    else:
        gap_ns = frac(gap_ns)
    items = _payload_items(payload, data_bits)

    events = []
    t = frac(start_ns) + frac(idle_ns)
    level = 1

    def drive(tv, v):
        nonlocal level
        if v != level:
            events.append((rnd(tv), PIN, v))
            level = v

    for value, _is_addr in items:
        drive(t, 0)                      # start bit
        for i in range(data_bits):
            bit = (value >> i) & 1
            drive(t + (i + 1) * actual, bit)
        stop_t = t + (data_bits + 1) * actual
        drive(stop_t, 1)                 # stop bit
        t = stop_t + actual + gap_ns     # frame + idle gap
    return events


def gen_uart_break(*, bit_period_ns=None, baud=None, break_ns=None,
                   data_bits=8, idle_ns=1000, start_ns=0):
    """Generate a lone break condition: line held low long enough to be
    >= (data_bits + 2) bit periods (default exactly that)."""
    if (baud is None) == (bit_period_ns is None):
        raise ValueError("give exactly one of baud= or bit_period_ns=")
    bp = bit_period_from_baud(baud) if baud is not None else frac(bit_period_ns)
    low = frac(break_ns) if break_ns is not None else (data_bits + 3) * bp
    t = frac(start_ns) + frac(idle_ns)
    return [(rnd(t), PIN, 0), (rnd(t + low), PIN, 1)]


def check_uart(src, *, data_bits=8, baud=None, bit_period_ns=None,
               pin=PIN, t_end_ns=None, break_bits=None):
    """Decode and validate a UART TX waveform.

    src: list of (t, pin, value) events, a wave.Sampler, or a callable
         fn(pin, t_ns) (then t_end_ns is required).
    Checks: framing (stop bit high), break detection (line low >=
    (data_bits+3) bit periods, or break_bits if given). Baud accuracy is
    not flagged (the generator may inject baud error); sampling is done at
    mid-bit of every bit using the *nominal* bit period, which is what a
    real UART with a matched clock does.
    Returns UartResult; result.ok is True iff no violations and all frames
    have valid stop bits.
    """
    if (baud is None) == (bit_period_ns is None):
        raise ValueError("give exactly one of baud= or bit_period_ns=")
    bp = bit_period_from_baud(baud) if baud is not None else frac(bit_period_ns)
    if break_bits is None:
        break_bits = data_bits + 3  # > full frame; see gen_uart_break
    defaults = {pin: 1}
    s = as_sampler(src, defaults=defaults, default=1,
                   t_end_ns=t_end_ns, pins=[pin])
    t_end = t_end_ns if t_end_ns is not None else s.t_end + rnd(bp) + 1

    result = UartResult()
    events = s.edges(pin, 0, t_end + 1)
    i = 0
    # find start bits: falling edges while line idle-high
    while i < len(events):
        t_fall, v = events[i]
        i += 1
        if v != 0:
            continue
        # is this a break? measure low run length from history
        low_start = t_fall
        # find next rising edge
        j = i
        t_rise = None
        while j < len(events):
            if events[j][1] == 1:
                t_rise = events[j][0]
                break
            j += 1
        low_len = (t_rise if t_rise is not None else t_end) - low_start
        if Fraction(low_len) >= break_bits * bp - 1:  # 1 ns emit-rounding slack
            result.violations.append(UartViolation(
                low_start, "break",
                f"line low for {low_len} ns (>= {break_bits} bit times)"))
            if t_rise is not None:
                i = j + 1
            else:
                i = len(events)
            continue
        # normal frame decode
        bits = []
        for b in range(data_bits):
            t_sample = frac(t_fall) + (b + Fraction(1, 2) + 1) * bp  # +1: skip start bit
            bits.append(s.value_at(pin, rnd(t_sample)))
        stop_t = frac(t_fall) + (data_bits + Fraction(3, 2)) * bp
        stop_ok = s.value_at(pin, rnd(stop_t)) == 1
        value = 0
        for idx, bit in enumerate(bits):
            value |= (bit & 1) << idx
        if data_bits == 9:
            data9, is_addr = value & 0xFF, bool((value >> 8) & 1)
            frame_val, is_addr_f = data9, is_addr
        else:
            frame_val, is_addr_f = value, False
        if not stop_ok:
            result.violations.append(UartViolation(
                t_fall, "framing_error",
                f"stop bit low for frame {frame_val:#x}"))
        result.frames.append(UartFrame(frame_val, is_addr_f, t_fall, stop_ok, data_bits))
        # resync: continue scanning from the stop bit midpoint
        while i < len(events) and events[i][0] < rnd(stop_t):
            i += 1
    return result


def check_uart_timing(src, *, data_bits=8, baud=None, bit_period_ns=None, tol=0.03,
                      pin=PIN, t_end_ns=None):
    """Baud accuracy of a TX waveform. check_uart() samples at the nominal mid-bit and does not
    flag a wrong baud rate: a transmitter 10% fast still decodes (to wrong bytes) with ok=True, because its
    short stop bit is read as idle. This check measures instead: in every frame, each edge after the start edge
    must lie within tol * (k * bit period) + 2 ns of an integer number k of nominal bit periods from that start
    edge. Returns a UartResult whose violations have kind "baud_error"; frames are not decoded here."""
    if (baud is None) == (bit_period_ns is None):
        raise ValueError("give exactly one of baud= or bit_period_ns=")
    bp = bit_period_from_baud(baud) if baud is not None else frac(bit_period_ns)
    s = as_sampler(src, defaults={pin: 1}, default=1, t_end_ns=t_end_ns, pins=[pin])
    t_end = t_end_ns if t_end_ns is not None else s.t_end + rnd(bp) + 1
    edges = s.edges(pin, 0, t_end + 1)
    result = UartResult()
    i = 0
    frame_len = (data_bits + 1) * bp
    while i < len(edges):
        t0, v = edges[i]
        i += 1
        if v != 0:
            continue
        j = i
        while j < len(edges) and edges[j][0] < frac(t0) + frame_len + bp / 2:
            k = round((frac(edges[j][0]) - frac(t0)) / bp)
            err = abs(frac(edges[j][0]) - frac(t0) - k * bp)
            if err > Fraction(tol) * k * bp + 2:
                result.violations.append(UartViolation(
                    edges[j][0], "baud_error",
                    f"edge {edges[j][0]} ns is {float(err):.0f} ns from bit boundary {k} of the frame that starts at {t0} ns"))
            j += 1
        i = j
    return result

