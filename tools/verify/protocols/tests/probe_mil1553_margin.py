#!/usr/bin/env python3
"""probe_mil1553_margin.py [runs]: how much timing error the MIL-STD-1553B receiver program tolerates, on the chip model.

Not a pass/fail check and not part of run_all.sh. For each row it sends `runs` random message sets (default 12; five
bursts of 1 to 4 words each, some words with wrong parity, gaps of 4 to 12 us, each set at another phase to the clock)
through programs/mil1553_rx.pdl on the Python chip model and counts the sets in which the pushed words or the number
of ERR pulses differ from what was sent. Rows: bit time (ns), time both receiver outputs are low at a zero crossing
(ns), and a random shift of every edge (ns, uniform; two neighbouring edges can then be twice that apart from ideal).
Run from the repository root with the repository venv active: python3 tools/verify/protocols/tests/probe_mil1553_margin.py
"""
import os
import random
import sys
from fractions import Fraction

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
from scenlib import golden, run, scenarios  # noqa: E402
import mil1553 as m  # noqa: E402

ROWS = [        # (bit_ns, dead_ns, jitter_ns)
    (1000, 0, 0), (1000, 40, 0), (1000, 100, 0), (1000, 200, 0),
    (999, 40, 0), (1001, 40, 0), (960, 100, 0), (1040, 100, 0), (1002, 200, 0), (980, 200, 0),
    (1000, 40, 75), (1000, 40, 85), (1000, 40, 100),
]


def trial(frames, seed, bit_ns, dead_ns, jitter_ns):
    """One random message set; True when the chip model reports exactly what was sent."""
    rnd = random.Random(seed)
    bursts = []
    for b in range(5):
        words = []
        for i in range(rnd.randint(1, 4)):
            if i == 0 or rnd.random() < 0.2:
                sync = m.SYNC_CMD
            else:
                sync = m.SYNC_DATA
            if rnd.random() < 0.7:
                data = rnd.getrandbits(16)
            else:
                data = rnd.choice([0, 0xFFFF, 0xAAAA, 0x5555, 0x8000, 1])
            if rnd.random() < 0.2:
                words.append((sync, data, 1 ^ m.parity_bit(data)))
            else:
                words.append((sync, data))
        gap = 0
        if b:
            gap = rnd.choice([4000, 4000, 5000, 8000, 12000])
        bursts.append((gap, words))
    wave = m.gen_bus(bursts, t0=5000 + 3 * seed, bit_ns=bit_ns, dead_ns=dead_ns)
    jit = random.Random(seed + 1000)

    def events(pin):
        out = []
        for (t, v) in wave[pin][1:]:
            if jitter_ns:
                t += jit.randint(-jitter_ns, jitter_ns)
            out.append((Fraction(t), v))
        return out
    rxp, rxn = events(m.RXP), events(m.RXN)
    sc = scenarios.mil1553_rx()
    sc.ext = {"P8": rxp, "P9": rxn}
    sc.nclk = int((max(t for t, _v in rxp + rxn) + 6000) / sc.clk_ns)
    res = run.run_model(sc, frames=frames, stim=sc.stimulus())
    want = []
    n_bad = 0
    for _gap, words in bursts:
        for w in words:
            if len(w) == 3:
                n_bad += 1
            else:
                ty = 0
                if w[0] == m.SYNC_CMD:
                    ty = 3
                want.append((ty << 17) | (w[1] << 1) | m.parity_bit(w[1]))
    got = [x & 0x7FFFF for x in res.fifo_words(0)]
    n_err = len(golden._pulses(res.level_list("U1")))
    return got == want and n_err == n_bad


runs = 12
if len(sys.argv) > 1:
    runs = int(sys.argv[1])
frames = scenarios.mil1553_rx().frames()
print("bit time ns | both outputs low ns | edge shift +/- ns | wrong of %d" % runs)
for (bit_ns, dead_ns, jitter_ns) in ROWS:
    wrong = 0
    for seed in range(runs):
        if not trial(frames, seed, bit_ns, dead_ns, jitter_ns):
            wrong += 1
    print("%11d | %19d | %17d | %d" % (bit_ns, dead_ns, jitter_ns, wrong))
