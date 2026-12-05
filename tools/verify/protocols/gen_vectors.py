#!/usr/bin/env python3
"""gen_vectors.py <scenario|all> [--no-rtl] : build, run, check and write the vectors of the protocol scenarios.

Per scenario: assemble the programs (tools/gpihost gpasm, pack_bitstream frames), build the stimulus, run the Python
chip model (gpmodel.GPIHostOracle), run the same frames and stimulus on the RTL (tb/tb_core_harness.v + tb/core_harness.v around the
chip blocks of rtl/, Icarus), apply the protocol checks (scenlib/golden.py) to both runs, compare model and RTL clock by clock,
and write out/vectors/<name>/ with the RTL run as the expected values (the RTL is the reference).
Prints one line per scenario "<name> PASS|FAIL ..." and exits non-zero if any check failed.
"""
import os
import sys
import traceback

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from scenlib import run, vectors  # noqa: E402
from scenlib.scenarios import SCENARIOS  # noqa: E402


def fmt_checks(tag, checks):
    lines = []
    for name, ok, detail in checks:
        lines.append("%s %s: %s | %s" % ("PASS" if ok else "FAIL", tag, name, detail))
    return lines


def one(name, use_rtl=True):
    sc = SCENARIOS[name]()
    frames = sc.frames()
    stim = sc.stimulus()
    m = run.run_model(sc, frames=frames, stim=stim)
    cm = sc.checks(m)
    lines = ["scenario %s: %s" % (name, sc.title), "clock %s ns, %d clocks, %d frames" % (
        float(sc.clk_ns), sc.nclk, len(frames)), "model run %.1f s" % m.seconds]
    lines += fmt_checks("model", cm)
    ok_model = all(ok for _n, ok, _d in cm)
    ok_rtl = None
    same = None
    ref = m
    if use_rtl:
        r = run.run_rtl(sc, frames=frames, stim=stim)
        cr = sc.checks(r)
        lines.append("rtl run %.1f s (harness tb/tb_core_harness.v + tb/core_harness.v, log out/sim/%s/sim.log)" % (r.seconds, name))
        lines += fmt_checks("rtl", cr)
        ok_rtl = all(ok for _n, ok, _d in cr)
        n, bad, fifo_eq = run.compare(m, r)
        same = (n == 0) and fifo_eq
        lines.append("%s model==rtl: %d clocks differ, fifo equal %s" % ("PASS" if same else "FAIL", n, fifo_eq))
        lines += ["  " + b for b in bad]
        if not fifo_eq:
            lines.append("  model fifo %s" % ([(e, "%08x" % w, k) for e, w, k in m.fifo],))
            lines.append("  rtl   fifo %s" % ([(e, "%08x" % w, k) for e, w, k in r.fifo],))
        ref = r
    verdict = ok_model and (ok_rtl is not False) and (same is not False)
    lines.append("RESULT %s %s (golden-on-model %s, golden-on-rtl %s, model==rtl %s)" % (
        name, "PASS" if verdict else "FAIL", ok_model, ok_rtl, same))
    txt = "\n".join(lines) + "\n"
    vectors.write(sc, ref, frames, txt)
    return verdict, ok_model, ok_rtl, same, txt


args = [a for a in sys.argv[1:] if not a.startswith("--")]
use_rtl = "--no-rtl" not in sys.argv
if len(args) != 1:
    print("usage: gen_vectors.py <scenario|all> [--no-rtl]; scenarios: %s" % " ".join(SCENARIOS))
    sys.exit(2)
names = list(SCENARIOS) if args[0] == "all" else [args[0]]
n_fail = 0
for nm in names:
    if nm not in SCENARIOS:
        print("%s FAIL unknown scenario" % nm)
        n_fail += 1
        continue
    try:
        verdict, okm, okr, same, txt = one(nm, use_rtl)
    except Exception:  # a crash is a failed scenario, with its trace
        print("%s FAIL exception:\n%s" % (nm, traceback.format_exc()))
        n_fail += 1
        continue
    sys.stdout.write(txt)
    print("%s %s" % (nm, "PASS" if verdict else "FAIL"))
    if not verdict:
        n_fail += 1
sys.exit(1 if n_fail else 0)
