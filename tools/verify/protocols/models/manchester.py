"""Manchester (IEEE 802.3 style) reference model (generator + decoder).

Convention: G.E. Thomas.
  0 = low->high mid-bit transition (rising edge mid-cell)
  1 = high->low mid-bit transition (falling edge mid-cell)
i.e. a falling edge at mid-cell encodes 1. (IEEE 802.3 clause 3 uses the
inverse photo-polarity convention; this model is G.E. Thomas as requested.)

Timing: default bit rate 10 Mbit/s (half-bit = 50 ns), IEEE 802.3 10BASE-T.
Configurable via bit_rate.

Frame: idle (low), preamble 7 x 0xAA (10101010), SFD 0xAB (10101011),
then payload bytes. Preamble and SFD are configurable / can be disabled.
Polarity 'normal' (as above) or 'inverted' (0/1 swapped).

Decoder bit-slip resilience: the decoder re-synchronises the bit grid on
EVERY mid-cell edge it observes. Each expected mid-cell position is matched
against an observed edge within +/- half/2; the error is folded into the
grid offset so accumulated clock error does not grow without bound. A cell
with no mid-cell edge (beyond the resync window) is flagged as a violation
("no mid-bit transition"), which also bounds the damage from a slipped bit.
Note: the decoder assumes the first edge encountered starts the preamble's
first cell boundary OR mid-cell; with t0 inferred from the first edge, the
preamble guarantees a transition every half-bit, so the grid self-aligns.
"""
from __future__ import annotations

from typing import List, Optional, Sequence

from common import CheckResult, Event, Waveform, edges

NS_PER_S = 1_000_000_000


def _half_ns(bit_rate: float) -> int:
    return int(NS_PER_S / bit_rate // 2)


def gen_frame(payload: bytes, bit_rate: float = 10_000_000,
              polarity: str = "normal",
              preamble: bytes = b"\xaa" * 7,
              sfd: Optional[int] = 0xAB,
              t0: int = 0) -> Waveform:
    """Generate a Manchester frame. Bits are MSB-first per byte."""
    if polarity not in ("normal", "inverted"):
        raise ValueError("polarity must be 'normal' or 'inverted'")
    half = _half_ns(bit_rate)
    one_is_falling = (polarity == "normal")  # G.E. Thomas: 1 = falling mid-bit

    bits: List[int] = []
    for b in preamble:
        bits += [(b >> i) & 1 for i in range(7, -1, -1)]
    if sfd is not None:
        bits += [(sfd >> i) & 1 for i in range(7, -1, -1)]
    for b in payload:
        bits += [(b >> i) & 1 for i in range(7, -1, -1)]

    ev: List[Event] = [(0, 0)]
    level = 0
    t = t0
    for bit in bits:
        want_falling = (bit == 1) == one_is_falling
        mid_level = 0 if want_falling else 1  # level after the mid-cell edge
        start_level = 1 - mid_level
        if level != start_level:  # cell-boundary transition
            ev.append((t, start_level))
            level = start_level
        ev.append((t + half, mid_level))      # mid-cell transition
        level = mid_level
        t += 2 * half
    return {"LINE": ev}


def check_frame(wave: Waveform, bit_rate: float = 10_000_000,
                polarity: str = "normal",
                preamble: bytes = b"\xaa" * 7,
                sfd: Optional[int] = 0xAB,
                expect_payload: Optional[bytes] = None,
                pin: str = "LINE",
                t0: Optional[int] = None) -> CheckResult:
    ev = wave.get(pin, [])
    if len(ev) < 2:
        return CheckResult(False, ["empty waveform"])
    es = list(edges(ev))
    if not es:
        return CheckResult(False, ["no transitions"])
    pre_bits = [(b >> k) & 1 for b in preamble for k in range(7, -1, -1)]
    if sfd is not None:
        pre_bits += [(sfd >> k) & 1 for k in range(7, -1, -1)]
    # Two possible grid origins: first edge is a cell-boundary transition
    # (t0 = es[0].t) or a mid-cell transition (t0 = es[0].t - half).
    candidates = [t0] if t0 is not None else [es[0][0], es[0][0] - _half_ns(bit_rate)]
    results = [_decode(es, bit_rate, polarity, g, pre_bits, expect_payload)
               for g in candidates]
    # pick candidate with fewest preamble mismatches, then fewest errors
    def score(r):
        return (sum(1 for a, b in zip(r["bits"], pre_bits) if a != b), len(r["errors"]))
    best = min(results, key=score)
    return _finish(best, pre_bits, len(preamble) * 8, sfd, expect_payload)


def _decode(es, bit_rate, polarity, grid0, pre_bits, expect_payload):
    half = _half_ns(bit_rate)
    one_is_falling = (polarity == "normal")
    errors: List[str] = []
    bits: List[int] = []
    offset = 0
    edge_idx = 0
    n_total = (len(pre_bits) + 8 * len(expect_payload)) if expect_payload is not None else 10_000
    i = 0
    while i < n_total:
        mid = grid0 + i * 2 * half + offset + half
        best = None
        j = edge_idx
        while j < len(es):
            tt = es[j][0]
            if tt < mid - half // 2:
                edge_idx = j + 1
                j += 1
                continue
            if tt <= mid + half // 2:
                best = (j, es[j])
            break
        if best is None:
            if expect_payload is None:
                break
            errors.append(f"bit {i}: no mid-bit transition near t={mid} ns "
                          f"(violation: missing mid-bit edge / bit slip?)")
            bits.append(-1)
            i += 1
            continue
        j, (tt, old, new) = best
        edge_idx = j + 1
        offset += tt - mid
        falling = (new == 0)
        bits.append((1 if falling else 0) if one_is_falling else (0 if falling else 1))
        i += 1
    payload_bits = bits[len(pre_bits):]
    payload = bytearray()
    for off in range(0, len(payload_bits) - (len(payload_bits) % 8), 8):
        b = 0
        for k in range(8):
            bit = payload_bits[off + k]
            b = (b << 1) | (0 if bit < 0 else bit)
        payload.append(b)
    return {"bits": bits, "errors": errors, "payload": bytes(payload),
            "resync_ns": offset}


def _finish(res, pre_bits, preamble_bitlen, sfd, expect_payload):
    errors = list(res["errors"])
    bits = res["bits"]
    n_pre_only = preamble_bitlen
    if bits[:n_pre_only] != pre_bits[:n_pre_only]:
        errors.append("preamble mismatch (expected 10101010 ... pattern)")
    if sfd is not None and len(bits) >= n_pre_only + 8:
        sfd_bits = pre_bits[n_pre_only:n_pre_only + 8]
        if bits[n_pre_only:n_pre_only + 8] != sfd_bits:
            errors.append("start-frame delimiter mismatch (expected 0xAB)")
    if expect_payload is not None and res["payload"] != expect_payload:
        errors.append(f"payload {res['payload'].hex()} != expected {expect_payload.hex()}")
    return CheckResult(not errors, errors,
                       {"payload": res["payload"], "nbits": len(bits),
                        "resync_ns": res["resync_ns"]})
