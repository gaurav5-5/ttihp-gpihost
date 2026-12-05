#!/usr/bin/env python3
"""test_checks.py: the protocol checks must be able to fail.

For every scenario in scenlib.scenarios: (1) an empty run (no clocks, no FIFO words) must fail its checks; (2) the
expected run from out/vectors/<name>/ with bits 30 and 0 of the first FIFO word flipped must fail (only where the
scenario checks FIFO word contents); (3) the expected run without its FIFO words must fail (where it has some);
(4) the expected run with every chip-driven pad inverted (uo_out, and uio pads while uio_oe = 1) must fail (where the
chip drives any pad); at least one of (2)-(4) must apply; (5) the expected run as written must pass.
Prints one line per case and "RESULT: PASS" / "RESULT: FAIL"; exits non-zero on failure.
"""
import gzip
import os
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
from scenlib import paths, run  # noqa: E402
from scenlib.scenarios import SCENARIOS  # noqa: E402


def load_expected(sc):
    d = os.path.join(paths.VECTORS, sc.name)
    pins = os.path.join(d, "pins.txt")
    if os.path.exists(pins + ".gz"):
        fh = gzip.open(pins + ".gz", "rt")
    elif os.path.exists(pins):
        fh = open(pins)
    else:
        return None
    rows, ext_uio, ext_ui = [], [], []
    with fh:
        next(fh)
        for line in fh:
            a = [int(x, 16) for x in line.split()[1:]]
            ext_uio.append(a[0])
            ext_ui.append(a[1])
            rows.append(tuple(a[2:6]))
    fifo, st, ovf = [], 0, 0
    with open(os.path.join(d, "fifo.txt")) as f2:
        for line in f2:
            if line.startswith("#"):
                continue
            a = line.split()
            if a[0] == "S":
                st, ovf = int(a[1], 16), int(a[2], 16)
            else:
                fifo.append((int(a[0]), int(a[1], 16), int(a[2])))
    return run.RunResult(sc, "vectors", ext_uio, ext_ui, rows, fifo, st, ovf, 0.0)


def verdict(sc, res):
    try:
        return all(ok for _n, ok, _d in sc.checks(res))
    except Exception as exc:  # a check that crashes on bad input counts as a failed check
        print("    (check raised %s: %s)" % (type(exc).__name__, exc))
        return False


bad = 0
for name, mk in SCENARIOS.items():
    sc = mk()
    empty = run.RunResult(sc, "empty", [], [], [], [], 0, 0, 0.0)
    v = verdict(sc, empty)
    print("%s %s: empty run must fail -> %s" % ("ok  " if not v else "BAD ", name, "fails" if not v else "passes"))
    bad += 1 if v else 0
    exp = load_expected(sc)
    if exp is None:
        print("skip %s: no vectors yet" % name)
        continue
    applied = 0
    if exp.fifo and sc.fifo_content:
        applied += 1
        e, w, k = exp.fifo[0]
        wrong = run.RunResult(sc, "wrong", exp.ext_uio, exp.ext_ui, exp.rows, [(e, w ^ ((1 << 30) | 1), k)] + exp.fifo[1:],
                              exp.status, exp.ovf, 0.0)
        v = verdict(sc, wrong)
        print("%s %s: FIFO bits 30 and 0 flipped must fail -> %s" % ("ok  " if not v else "BAD ", name,
                                                                "fails" if not v else "passes"))
        bad += 1 if v else 0
    if exp.fifo:
        applied += 1
        nofifo = run.RunResult(sc, "nofifo", exp.ext_uio, exp.ext_ui, exp.rows, [], exp.status, exp.ovf, 0.0)
        v = verdict(sc, nofifo)
        print("%s %s: no FIFO words must fail -> %s" % ("ok  " if not v else "BAD ", name,
                                                         "fails" if not v else "passes"))
        bad += 1 if v else 0
    drives = any(r[2] for r in exp.rows) or any(r[3] for r in exp.rows)
    if drives:
        applied += 1
        inv = [((r[0] ^ r[2]) & 0xFF, r[1], r[2], r[3] ^ 0x3F) for r in exp.rows]
        wrong2 = run.RunResult(sc, "inverted", exp.ext_uio, exp.ext_ui, inv, exp.fifo, exp.status, exp.ovf, 0.0)
        v = verdict(sc, wrong2)
        print("%s %s: inverted chip-driven pads must fail -> %s" % ("ok  " if not v else "BAD ", name,
                                                                     "fails" if not v else "passes"))
        bad += 1 if v else 0
    if applied == 0:
        print("BAD  %s: no wrong-vector case applies" % name)
        bad += 1
    v = verdict(sc, exp)
    print("%s %s: the written vectors must pass -> %s" % ("ok  " if v else "BAD ", name, "passes" if v else "fails"))
    bad += 0 if v else 1
print("RESULT: %s (%d bad cases)" % ("PASS" if bad == 0 else "FAIL", bad))
sys.exit(1 if bad else 0)
