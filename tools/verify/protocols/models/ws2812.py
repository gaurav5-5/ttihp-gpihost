"""WS2812 / NeoPixel reference model (generator + checker).

Timing constants (ns) and sources:
  800 kHz (WS2812B datasheet, "WS2812B Intelligent control LED integrated light source"):
    T0H = 400 ns (typ, tolerance +/-150)   T0L = 850 ns
    T1H = 800 ns (typ, tolerance +/-150)   T1L = 450 ns
    T_RESET > 50 us (we drive 280 us, the commonly used value)
    Bit period = 1250 ns (800 kHz)
  400 kHz (WS2811, [ESTIMATE] - commonly published values, datasheets vary):
    T0H = 500 ns   T0L = 2000 ns
    T1H = 1200 ns  T1L = 1300 ns
    T_RESET > 50 us (we drive 280 us)
    Bit period = 2500 ns (400 kHz)
Protocol: 24-bit GRB per pixel, MSB first, arbitrary pixel count,
a low reset gap > 50 us latches the frame.
"""
from __future__ import annotations

from typing import List, Optional, Sequence, Tuple

from common import CheckResult, Event, Waveform, edges, level_at

NS_PER_US = 1_000

TIMINGS = {
    "800k": dict(t0h=400, t0l=850, t1h=800, t1l=450, tol=150, period=1250),
    "400k": dict(t0h=500, t0l=2000, t1h=1200, t1l=1300, tol=150, period=2500),
}
RESET_NS = 280_000            # low > 50 us latches frame
RESET_MIN = 50_000

DIN = "DIN"


def gen_frame(pixels: Sequence[Tuple[int, int, int]], rate: str = "800k",
              t0: int = 0, reset_ns: int = RESET_NS) -> Waveform:
    """pixels: sequence of (r, g, b). Emits GRB, MSB first, then reset low."""
    tm = TIMINGS[rate]
    ev: List[Event] = [(0, 0)]
    t = t0
    for (r, g, b) in pixels:
        for byte in (g, r, b):
            for i in range(7, -1, -1):
                bit = (byte >> i) & 1
                hi = tm["t1h"] if bit else tm["t0h"]
                lo = tm["t1l"] if bit else tm["t0l"]
                ev.append((t, 1))
                ev.append((t + hi, 0))
                t += hi + lo
    ev.append((t, 0))  # reset gap already low; mark start of it
    ev.append((t + reset_ns, 0))
    return {DIN: ev}


def check_frame(wave: Waveform, expected: Optional[Sequence[Tuple[int, int, int]]] = None,
                rate: str = "800k", pin: str = DIN) -> CheckResult:
    tm = TIMINGS[rate]
    ev = wave.get(pin, [])
    errs: List[str] = []
    # Trailing low gap >= RESET_MIN?
    if not ev:
        return CheckResult(False, ["empty waveform"])
    # find last rising edge; reset gap runs from last falling edge to end of events
    es = list(edges(ev))
    falls = [t for t, o, n in es if n == 0]
    rises = [t for t, o, n in es if n == 1]
    if not rises:
        return CheckResult(False, ["no data bits found"])
    end_t = ev[-1][0]
    if end_t - falls[-1] < RESET_MIN:
        errs.append(f"reset gap {end_t - falls[-1]} ns < {RESET_MIN} ns")
    # classify each bit by its high-pulse width
    mid = (tm["t0h"] + tm["t1h"]) / 2
    bits: List[int] = []
    for i, r in enumerate(rises):
        f = next((t for t in falls if t > r), None)
        if f is None:
            errs.append(f"bit {i}: no falling edge after rising edge at {r} ns")
            continue
        hi = f - r
        if abs(hi - tm["t0h"]) <= tm["tol"]:
            bits.append(0)
        elif abs(hi - tm["t1h"]) <= tm["tol"]:
            bits.append(1)
        else:
            errs.append(f"bit {i}: high pulse {hi} ns matches neither "
                        f"T0H {tm['t0h']}+/-{tm['tol']} nor T1H {tm['t1h']}+/-{tm['tol']}")
            bits.append(-1)
    # low-time sanity per bit (skip the final reset gap: it follows the last fall)
    for i in range(len(rises)):
        f = next(t for t in falls if t > rises[i])
        nxt = rises[i + 1] if i + 1 < len(rises) else None
        lo = (nxt - f) if nxt is not None else (end_t - f)
        if i == len(rises) - 1:
            continue  # trailing reset gap is long by design
        nominal = tm["t1l"] if bits[i] == 1 else tm["t0l"]
        if abs(lo - nominal) > tm["tol"] + 50:
            errs.append(f"bit {i}: low time {lo} ns out of tolerance (nominal {nominal} ns)")
    if len(bits) % 24 != 0:
        errs.append(f"bit count {len(bits)} not a multiple of 24")
    pixels = []
    for off in range(0, len(bits) - (len(bits) % 24), 24):
        chunk = bits[off:off + 24]
        vals = []
        for j in range(3):
            b = 0
            for k in range(8):
                b = (b << 1) | (1 if chunk[j * 8 + k] == 1 else 0)
            vals.append(b)
        g, r_, b_ = vals
        pixels.append((r_, g, b_))
    if expected is not None and pixels != list(expected):
        errs.append(f"decoded pixels {pixels} != expected {list(expected)}")
    return CheckResult(not errs, errs, {"pixels": pixels, "nbits": len(bits)})
