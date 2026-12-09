"""MIL-STD-1553B word-level reference model (generator + decoder).

The model works on the two receiver outputs of a bus transceiver, as digital logic sees the bus:
  RXP = 1 while the bus voltage is positive, RXN = 1 while it is negative, both 0 while the bus is quiet.

Numbers (MIL-STD-1553B):
  bit rate 1 Mbit/s, one bit time = 1000 ns; Manchester II bi-phase level:
    logic 1 = positive first half, negative second half; logic 0 = negative first half, positive second half
  word = 20 bit times: sync (3 bit times), 16 data bits (most significant first), 1 parity bit (odd parity over
    the 16 data bits and the parity bit)
  sync of a command or status word: positive for 1.5 bit times, then negative for 1.5 bit times
  sync of a data word:              negative for 1.5 bit times, then positive for 1.5 bit times
  the words of one message part follow each other with no gap
  gap between messages and the response time of a remote terminal: measured from the mid-bit zero crossing of
    the last parity bit to the mid zero crossing of the next sync; at least 4000 ns (response: at most 12000 ns)

Time base: integer nanoseconds. The decoder samples the bus at the quarter points of every half bit time, counted
from the first activity of a burst; it knows nothing of the chip.
"""
from __future__ import annotations

from typing import List, Optional, Sequence, Tuple

from common import CheckResult, Waveform, level_at

BIT_NS = 1000
WORD_BITS = 20
SYNC_CMD = "C"          # command or status word
SYNC_DATA = "D"
GAP_MIN_NS = 4000
RXP = "RXP"
RXN = "RXN"


def parity_bit(data: int) -> int:
    """Odd parity: the bit that makes the number of ones in data + parity odd."""
    ones = bin(data & 0xFFFF).count("1")
    if ones % 2 == 0:
        return 1
    return 0


def command_word(rt: int, transmit: int, subaddress: int, count: int) -> int:
    """Command word: RT address [15:11], transmit/receive [10], subaddress [9:5], word count [4:0] (32 -> 0)."""
    if not (0 <= rt <= 31 and transmit in (0, 1) and 0 <= subaddress <= 31 and 1 <= count <= 32):
        raise ValueError("command word field out of range")
    return (rt << 11) | (transmit << 10) | (subaddress << 5) | (count & 31)


def status_word(rt: int, flags: int = 0) -> int:
    """Status word: RT address [15:11], status bits [10:0]."""
    if not (0 <= rt <= 31 and 0 <= flags <= 0x7FF):
        raise ValueError("status word field out of range")
    return (rt << 11) | flags


def word_halves(sync: str, data: int, parity: Optional[int] = None) -> List[int]:
    """The 40 half bit times of one word as bus polarities (+1 / -1). parity None = correct odd parity."""
    if sync == SYNC_CMD:
        h = [1, 1, 1, -1, -1, -1]
    elif sync == SYNC_DATA:
        h = [-1, -1, -1, 1, 1, 1]
    else:
        raise ValueError("sync must be %r or %r" % (SYNC_CMD, SYNC_DATA))
    if parity is None:
        parity = parity_bit(data)
    bits = [(data >> i) & 1 for i in range(15, -1, -1)] + [parity & 1]
    for b in bits:
        if b:
            h += [1, -1]
        else:
            h += [-1, 1]
    return h


def gen_bus(bursts: Sequence[Tuple[int, Sequence[tuple]]], t0: int = 0, bit_ns: int = BIT_NS,
            dead_ns: int = 0) -> Waveform:
    """Generate RXP / RXN for a list of bursts.

    bursts: [(gap_ns, [(sync, data) or (sync, data, parity), ...]), ...]. The words of one burst follow each other
    with no gap. gap_ns is measured from the mid-bit zero crossing of the last parity bit of the burst before to the
    mid zero crossing of the first sync of this burst; the first burst starts at t0 and its gap_ns is not used.
    dead_ns: each receiver output is high for dead_ns / 2 less at both ends of every polarity run (a transceiver
    reports neither polarity while the bus voltage is near zero).
    """
    half = bit_ns // 2
    d2 = dead_ns // 2
    runs = []                    # (t_start, t_end, polarity), merged over equal neighbours
    t_end_prev = None
    for i, (gap_ns, words) in enumerate(bursts):
        if not words:
            raise ValueError("a burst needs at least one word")
        if i == 0:
            t = t0
        else:
            t = t_end_prev + gap_ns - 2 * bit_ns     # parity mid = end - T/2; sync mid = start + 1.5 T
            if t < t_end_prev:
                raise ValueError("gap %d ns makes two bursts overlap" % gap_ns)
        for w in words:
            for p in word_halves(*w):
                if runs and runs[-1][2] == p and runs[-1][1] == t:
                    runs[-1] = (runs[-1][0], t + half, p)
                else:
                    runs.append((t, t + half, p))
                t += half
        t_end_prev = t
    wave = {RXP: [(0, 0)], RXN: [(0, 0)]}
    for (ta, tb, p) in runs:
        if p > 0:
            pin = RXP
        else:
            pin = RXN
        wave[pin].append((ta + d2, 1))
        wave[pin].append((tb - d2, 0))
    return wave


def check_bus(wave: Waveform, bit_ns: int = BIT_NS, expect: Optional[Sequence[tuple]] = None) -> CheckResult:
    """Decode RXP / RXN into words.

    decoded["words"]: one dict per word: sync ("C" / "D"), data, parity, parity_ok, burst (index), t_sync (start of
    the word), t_parity_mid. decoded["gaps"]: per burst after the first, the gap as gen_bus defines it.
    Errors: both outputs high, a sync that is neither pattern, a half bit pair that is not Manchester, a burst that is
    not a whole number of words, a gap under 4000 ns. A wrong parity bit is not an error of the decoder: the word is
    reported with parity_ok False. expect: [(sync, data, parity_ok), ...]; any difference is an error.
    """
    errors: List[str] = []
    rp, rn = wave.get(RXP, []), wave.get(RXN, [])
    half = bit_ns // 2
    times = sorted(set(t for (t, _v) in rp) | set(t for (t, _v) in rn))
    if len(times) < 2:
        return CheckResult(False, ["empty waveform"], {"words": [], "gaps": []})

    def pol(t):
        a, b = level_at(rp, t), level_at(rn, t)
        if a and b:
            return None
        if a:
            return 1
        if b:
            return -1
        return 0

    # polarity runs, then bursts: activity separated by quiet time of at least half a bit time
    seg = []
    for i, t in enumerate(times):
        p = pol(t)
        if p is None:
            errors.append("both receiver outputs high at t=%d ns" % t)
            p = 0
        if i + 1 < len(times):
            seg.append((t, times[i + 1], p))
    bursts = []
    cur = None
    for (ta, tb, p) in seg:
        if p != 0:
            if cur is None:
                cur = [ta, tb]
            else:
                cur[1] = tb
        elif cur is not None and (tb - ta) >= half:
            bursts.append(tuple(cur))
            cur = None
    if cur is not None:
        if pol(times[-1]) == 0:
            bursts.append(tuple(cur))       # the last event is the end of the last burst
        else:
            errors.append("the bus is still active at the end of the waveform")
    words = []
    gaps = []
    prev_parity_mid = None
    for bi, (ta, tb) in enumerate(bursts):
        n = int(round((tb - ta) / (WORD_BITS * bit_ns)))
        if n < 1 or abs((tb - ta) - n * WORD_BITS * bit_ns) > half // 2:
            errors.append("burst %d at t=%d ns lasts %d ns: not a whole number of 20-bit words" % (bi, ta, tb - ta))
            continue
        if prev_parity_mid is not None:
            g = (ta + 3 * half) - prev_parity_mid
            gaps.append(g)
            if g < GAP_MIN_NS - half // 4:
                errors.append("gap before burst %d is %d ns (< %d ns)" % (bi, g, GAP_MIN_NS))
        for k in range(n):
            base = ta + k * WORD_BITS * bit_ns
            hv = [pol(base + h * half + half // 2) for h in range(2 * WORD_BITS)]
            if hv[:6] == [1, 1, 1, -1, -1, -1]:
                sync = SYNC_CMD
            elif hv[:6] == [-1, -1, -1, 1, 1, 1]:
                sync = SYNC_DATA
            else:
                errors.append("burst %d word %d: bad sync %s" % (bi, k, hv[:6]))
                continue
            bits = []
            for i in range(17):
                pair = (hv[6 + 2 * i], hv[7 + 2 * i])
                if pair == (1, -1):
                    bits.append(1)
                elif pair == (-1, 1):
                    bits.append(0)
                else:
                    errors.append("burst %d word %d bit %d: not Manchester %s" % (bi, k, i, pair))
                    bits.append(0)
            data = 0
            for b in bits[:16]:
                data = (data << 1) | b
            words.append({"sync": sync, "data": data, "parity": bits[16],
                          "parity_ok": bits[16] == parity_bit(data), "burst": bi, "t_sync": base,
                          "t_parity_mid": base + 39 * half})
        prev_parity_mid = ta + n * WORD_BITS * bit_ns - half
    if not words:
        errors.append("no words decoded")
    if expect is not None:
        got = [(w["sync"], w["data"], w["parity_ok"]) for w in words]
        if got != [tuple(e) for e in expect]:
            errors.append("decoded %s, expected %s" % (
                [(s, "%04x" % d, p) for (s, d, p) in got], [(s, "%04x" % d, p) for (s, d, p) in expect]))
    return CheckResult(not errors, errors, {"words": words, "gaps": gaps})
