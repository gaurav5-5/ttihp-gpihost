#!/usr/bin/env python3
"""test_short_slots.py: the Python chip model must equal the RTL when an SRAM engine changes slot faster than its
slot table can prefetch.

The program is a UART transmitter on E0 whose reaction row leaves the idle slot right after the stop slot entered it
(a byte is waiting). With short slots the start slot then ends before the prefetch of its next slot is done, and the
engine runs a stale slot word. The assembler refuses such a program (gpasm, "entered by a reaction row"); here it is
assembled with a lowered minslot so that the stale word really happens, and the model has to show the same wrong
waveform as the RTL, clock by clock.

Usage: test_short_slots.py        (prints one line per case and RESULT: PASS or FAIL; exit 1 on FAIL)
"""
import os
import sys
from fractions import Fraction

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from scenlib import paths, run  # noqa: E402,F401
from scenlib.scenario import Scenario, gpasm  # noqa: E402

PDL = """
ctrl   pre=0 msb=0
timing BIT   period=%(bit)d e2=%(e2)d
timing START period=%(start)d
char   HI  e0=d1
char   LO  e0=d0
char   DAT e0=data
slot   IDLE  timing=BIT rep=forever s1=HI
slot   START timing=START s1=LO  next=DATA
slot   DATA  timing=BIT rep=7 s1=DAT next=STOP
slot   STOP  timing=BIT s1=HI  next=IDLE
row    scope=IDLE when=fifo goto=START do=pull%(window)s
"""
BYTES = [0xA3, 0x5E, 0x01]

# (name, clocks per bit, clocks of the start slot, row window, what the RTL does)
CASES = [
    ("all slots 6 clocks", 6, 6, "", "stale word"),
    ("all slots 7 clocks", 7, 7, "", "stale word"),
    ("all slots 8 clocks", 8, 8, "", "stale word"),
    ("all slots 9 clocks", 9, 9, "", "stale word"),
    ("all slots 10 clocks", 10, 10, "", "right"),
    ("all slots 12 clocks", 12, 12, "", "right"),
    ("start slot 10 clocks, the others 8", 8, 10, "", "right"),
    ("all slots 8 clocks, row only after edge 2 (clock 5 of the idle slot)", 8, 8, " window=after2", "right"),
]


class ShortSlots(Scenario):
    """A scenario whose E0 program is the text in .pdl_text, assembled with a lowered minslot."""
    pdl_text = ""

    def engine_maps(self):
        return {0: gpasm.assemble(self.pdl_text, engine_id=0, minslot=2)}


def uart_bytes(levels, nbit):
    """Bytes of an 8N1, LSB-first line given one level per clock; decoding starts at the first 1."""
    out = []
    i = 0
    while i < len(levels) and levels[i] != 1:
        i += 1
    while True:
        while i < len(levels) and levels[i] == 1:
            i += 1
        if i + 10 * nbit > len(levels):
            return out
        mid = [levels[i + k * nbit + nbit // 2] for k in range(10)]
        if mid[0] != 0 or mid[9] != 1:
            out.append(None)                       # framing error
            return out
        out.append(sum(mid[1 + j] << j for j in range(8)))
        i += 9 * nbit + nbit // 2


def one(name, bit, start, window):
    sc = ShortSlots(name="short_slots_%d_%d%s" % (bit, start, "_w" if window else ""), title=name, clk_ns=Fraction(20),
                    nclk=(len(BYTES) + 2) * 10 * max(bit, start) + 40, engines={},
                    in_sel={0: ["0", "0", "0", "0"]}, uo={"U0": "E0.1"}, tx_init={0: list(BYTES)})
    sc.pdl_text = PDL % {"bit": bit, "start": start, "e2": 4 if window else 63, "window": window}
    frames = sc.frames()
    stim = sc.stimulus()
    m = run.run_model(sc, frames=frames, stim=stim)
    r = run.run_rtl(sc, frames=frames, stim=stim)
    n, diff, fifo_eq = run.compare(m, r)
    return n, diff, fifo_eq, uart_bytes(r.level_list("U0"), bit)


def main():
    bad = 0
    for name, bit, start, window, expect in CASES:
        n, diff, fifo_eq, got = one(name, bit, start, window)
        right = got == BYTES
        ok = (n == 0) and fifo_eq and (right == (expect == "right"))
        if not ok:
            bad += 1
        print("%s  %s: model and RTL differ in %d clocks; the RTL sends %s (%s expected)" % (
            "ok  " if ok else "BAD ", name, n,
            " ".join("??" if b is None else "%02X" % b for b in got) or "nothing", expect))
        for d in diff[:4]:
            print("        " + d)
    print("RESULT: %s (%d bad cases)" % ("PASS" if bad == 0 else "FAIL", bad))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
