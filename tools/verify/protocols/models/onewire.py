"""1-Wire reference model (generator + checker).

Timing constants (ns) and sources:
  RESET_LOW_MIN      480_000  reset low pulse, minimum        [Maxim AN126 / DS18B20 datasheet, tRSTL]
  PRESENCE_DELAY_MIN  15_000  reset-release -> presence low   [DS18B20 datasheet, tPDH 15-60 us]
  PRESENCE_DELAY_MAX  60_000  (device may answer up to 60 us after release)
  PRESENCE_LOW_MIN    60_000  presence low, minimum           [DS18B20 datasheet, tPDL 60-240 us]
  PRESENCE_LOW_MAX   240_000  presence low, maximum
  WRITE0_LOW_MIN      60_000  write-0 slot, line low min      [Maxim AN126 / DS18B20, tLOW0 60-120 us]
  WRITE0_LOW_MAX     120_000
  WRITE1_LOW_MIN      1_000   write-1 slot, line low min      [Maxim AN126 / DS18B20, tLOW1 1-15 us]
  WRITE1_LOW_MAX     15_000
  READ_MASTER_LOW_MIN 1_000   read slot, master pull-low min/max [Maxim AN126, tLOW 1-15 us]
  READ_MASTER_LOW_MAX 15_000
  READ_SAMPLE_NS     15_000   master samples line ~15 us into read slot (tRDV)
  SLOT_MIN           60_000   time-slot window, min           [Maxim AN126, tSLOT 60-120 us]
  SLOT_MAX          120_000
  RECOVERY_MIN        1_000   recovery between slots, min     [DS18B20 datasheet, tREC >= 1 us]
  WRITE_RECOVERY?        -    (covered by RECOVERY_MIN)
1-Wire is LSB-first on the wire. ROM search / alarm search is NOT modelled
here (out of scope); only reset/presence, write slots and read slots.
"""
from __future__ import annotations

from typing import List, Optional

from common import CheckResult, Event, Waveform, edges, level_at

RESET_LOW_MIN = 480_000
RESET_LOW_TYP = 480_000
PRESENCE_DELAY_MIN, PRESENCE_DELAY_MAX = 15_000, 60_000
PRESENCE_LOW_MIN, PRESENCE_LOW_MAX = 60_000, 240_000
WRITE0_LOW_MIN, WRITE0_LOW_MAX = 60_000, 120_000
WRITE1_LOW_MIN, WRITE1_LOW_MAX = 1_000, 15_000
READ_MASTER_LOW_MIN, READ_MASTER_LOW_MAX = 1_000, 15_000
READ_SAMPLE_NS = 15_000
SLOT_MIN, SLOT_MAX = 60_000, 120_000
RECOVERY_MIN = 1_000

LINE = "OW"


def _set(level: int, t: int, ev: List[Event]):
    if ev and ev[-1][1] == level:
        return
    ev.append((t, level))


def gen_reset_presence(t0: int = 0, presence: bool = True,
                       presence_delay: int = 30_000,
                       presence_low: int = 120_000) -> Waveform:
    """Master reset pulse followed by device presence pulse (open-drain line)."""
    ev: List[Event] = [(0, 1)]
    _set(0, t0, ev)
    t_rel = t0 + RESET_LOW_TYP
    _set(1, t_rel, ev)
    if presence:
        p_fall = t_rel + presence_delay
        _set(0, p_fall, ev)
        _set(1, p_fall + presence_low, ev)
    return {LINE: ev}


def gen_write_byte(byte: int, t0: int = 0) -> Waveform:
    """One reset+presence followed by 8 write slots, LSB first."""
    ev: List[Event] = [(0, 1)]
    t = t0
    _set(0, t, ev); t_rel = t + RESET_LOW_TYP; _set(1, t_rel, ev)
    p_fall = t_rel + 30_000
    _set(0, p_fall, ev); _set(1, p_fall + 120_000, ev)
    t = p_fall + 120_000 + RECOVERY_MIN + 4_000
    for i in range(8):
        bit = (byte >> i) & 1
        _set(0, t, ev)
        low = 110_000 if bit == 0 else 6_000
        _set(1, t + low, ev)
        t += SLOT_MAX
    return {LINE: ev}


def gen_read_byte(byte: int, t0: int = 0) -> Waveform:
    """Read slots: master pulls low briefly, device drives the bit for 0, releases for 1."""
    ev: List[Event] = [(0, 1)]
    t = t0
    _set(0, t, ev); t_rel = t + RESET_LOW_TYP; _set(1, t_rel, ev)
    p_fall = t_rel + 30_000
    _set(0, p_fall, ev); _set(1, p_fall + 120_000, ev)
    t = p_fall + 120_000 + RECOVERY_MIN + 4_000
    for i in range(8):
        bit = (byte >> i) & 1
        _set(0, t, ev)                 # master start pulse
        t_rise = t + 6_000
        if bit == 0:
            _set(1, t + SLOT_MAX - 1_000, ev)   # device holds line low for slot
        else:
            _set(1, t_rise, ev)                 # released -> pulled high
        t += SLOT_MAX
    return {LINE: ev}


def check_reset(wave: Waveform, line: str = LINE) -> CheckResult:
    ev = wave.get(line, [])
    errs: List[str] = []
    es = list(edges(ev))
    falls = [t for t, o, n in es if o == 1 and n == 0]
    rises = [t for t, o, n in es if o == 0 and n == 1]
    if not falls:
        return CheckResult(False, ["no falling edge (no reset pulse)"])
    # reset pulse = first falling edge to following rising edge
    r0 = falls[0]
    r1 = next((t for t in rises if t > r0), None)
    if r1 is None:
        return CheckResult(False, ["reset pulse never released"])
    low = r1 - r0
    if low < RESET_LOW_MIN:
        errs.append(f"reset low {low} ns < {RESET_LOW_MIN} ns min")
    # presence: next falling edge after reset release
    p_fall = next((t for t in falls if t > r1), None)
    if p_fall is None:
        errs.append("missing presence pulse (no falling edge after reset release)")
        return CheckResult(False, errs)
    delay = p_fall - r1
    if not (PRESENCE_DELAY_MIN <= delay <= PRESENCE_DELAY_MAX):
        errs.append(f"presence delay {delay} ns outside [{PRESENCE_DELAY_MIN},{PRESENCE_DELAY_MAX}]")
    p_rise = next((t for t in rises if t > p_fall), None)
    if p_rise is None:
        errs.append("presence pulse never released")
    else:
        pw = p_rise - p_fall
        if not (PRESENCE_LOW_MIN <= pw <= PRESENCE_LOW_MAX):
            errs.append(f"presence low {pw} ns outside [{PRESENCE_LOW_MIN},{PRESENCE_LOW_MAX}]")
    return CheckResult(not errs, errs, {"reset_release_ns": r1})


def _slot_edges(ev: List[Event], after_ns: int):
    es = [(t, o, n) for (t, o, n) in edges(ev) if t >= after_ns]
    falls = [t for t, o, n in es if o == 1 and n == 0]
    rises = [t for t, o, n in es if o == 0 and n == 1]
    return falls, rises


def check_write_byte(wave: Waveform, expected: Optional[int] = None,
                     line: str = LINE) -> CheckResult:
    ev = wave.get(line, [])
    errs: List[str] = []
    r = check_reset(wave, line)
    errs.extend(f"reset: {e}" for e in r.errors)
    rel = r.decoded.get("reset_release_ns")
    after = rel if rel is not None else 0
    falls, rises = _slot_edges(ev, after)
    # drop the presence falling edge (it is the first fall after release)
    if falls and after and falls[0] <= after + PRESENCE_DELAY_MAX:
        falls = falls[1:]  # drop presence fall
    falls = falls[:8]
    if len(falls) != 8:
        errs.append(f"expected 8 write slots, found {len(falls)}")
    byte = 0
    prev_fall = None
    for i, f in enumerate(falls):
        rise = next((t for t in rises if t > f), None)
        if rise is None:
            errs.append(f"slot {i}: no rising edge")
            continue
        low = rise - f
        if WRITE0_LOW_MIN <= low <= WRITE0_LOW_MAX:
            bit = 0
        elif WRITE1_LOW_MIN <= low <= WRITE1_LOW_MAX:
            bit = 1
        else:
            errs.append(f"slot {i}: low pulse {low} ns is neither write-0 "
                        f"[{WRITE0_LOW_MIN},{WRITE0_LOW_MAX}] nor write-1 [{WRITE1_LOW_MIN},{WRITE1_LOW_MAX}]")
            bit = 0
        byte |= bit << i
        if prev_fall is not None:
            period = f - prev_fall
            if period < SLOT_MIN or period > SLOT_MAX + RECOVERY_MIN:
                errs.append(f"slot {i}: slot period {period} ns outside [{SLOT_MIN},{SLOT_MAX + RECOVERY_MIN}]")
        prev_fall = f
    if expected is not None and byte != expected:
        errs.append(f"decoded byte 0x{byte:02x} != expected 0x{expected:02x}")
    return CheckResult(not errs, errs, {"byte": byte})


def check_read_byte(wave: Waveform, expected: Optional[int] = None,
                    line: str = LINE) -> CheckResult:
    ev = wave.get(line, [])
    errs: List[str] = []
    r = check_reset(wave, line)
    errs.extend(f"reset: {e}" for e in r.errors)
    rel = r.decoded.get("reset_release_ns")
    after = rel if rel is not None else 0
    falls, rises = _slot_edges(ev, after)
    if falls and after and falls[0] <= after + PRESENCE_DELAY_MAX:
        falls = falls[1:]  # drop presence fall
    falls = falls[:8]
    if len(falls) != 8:
        errs.append(f"expected 8 read slots, found {len(falls)}")
    byte = 0
    for i, f in enumerate(falls):
        # Master pulse width is only measurable when the line actually rises
        # within the master's window; an open-drain device holding the line
        # low for a 0-bit hides the master release entirely.
        mr = next((t for t in rises if f < t <= f + READ_MASTER_LOW_MAX + 5_000), None)
        if mr is not None and mr - f > READ_MASTER_LOW_MAX:
            errs.append(f"slot {i}: master low {mr - f} ns > {READ_MASTER_LOW_MAX} ns")
        sample = level_at(ev, f + READ_SAMPLE_NS)
        bit = 0 if sample == 0 else 1
        byte |= bit << i
    if expected is not None and byte != expected:
        errs.append(f"decoded byte 0x{byte:02x} != expected 0x{expected:02x}")
    return CheckResult(not errs, errs, {"byte": byte})
