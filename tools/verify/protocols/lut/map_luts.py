#!/usr/bin/env python3
"""map_luts.py: map every lut/*.v onto the bx_block arch for K=16 and K=8 with tools/gpihost/bxmap.py
(compile_verilog: yosys, pack, place, equivalence check over 600 random clocks) and print the packed cell count
(bxmap's own pack + collapse_luts, the count compile_verilog checks against N). Exit 1 if any mapping fails."""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
from scenlib import paths  # noqa: E402
paths.setup_imports()
from gpihost import bxmap  # noqa: E402

# pins only from the ext names that both arch files have (pi0..pi7, pi0..3 rise / fall)
DESIGNS = {
    "crc8_glue": {"in": {"din": "pi1", "stb": "pi0_rise"},
                  "out": {"crc[%d]" % i: "bo%d" % i for i in range(8)}},
    # quad_dec with fixed bo0..bo4 fails place-and-route on both arches ("2 hard violations left", seeds 1, 2, 3, 5,
    # up to 30 tries); with the output pins left to the placer ("any") it maps on both.
    "quad_dec": {"in": {"a": "pi0", "b": "pi1"},
                 "out": dict([("step", "any"), ("dir", "any")] + [("pos[%d]" % i, "any") for i in range(3)])},
    "hs4_arb": {"in": {"req[%d]" % i: "pi%d" % i for i in range(4)},
                "out": {"gnt[%d]" % i: "bo%d" % i for i in range(4)}},
}
os.makedirs(paths.OUT, exist_ok=True)
bad = 0
for top, pm in DESIGNS.items():
    src = os.path.join(HERE, top + ".v")
    for k in ("K16", "K8"):
        arch = paths.ARCH[k]
        try:
            with tempfile.TemporaryDirectory(dir=paths.OUT, prefix="map_") as td:
                js = bxmap.run_yosys([src], top, td)
                n = bxmap.load_netlist(js, top)
                pmo = {"in": pm["in"], "out": {p: (None if b == "any" else int(b[2:])) for p, b in pm["out"].items()}}
                cells, _outs = bxmap.pack(n, pmo)
                cells, _r = bxmap.collapse_luts(cells)
                wmap = bxmap.compile_verilog([src], top, pm, arch)
            print("%-10s %-3s MAPPED cells=%d (N=16) words=%d equivalence-checked" % (top, k, len(cells), len(wmap)))
        except Exception as exc:  # report and continue
            print("%-10s %-3s FAILED %s: %s" % (top, k, type(exc).__name__, exc))
            bad += 1
print("RESULT: %s" % ("PASS" if bad == 0 else "FAIL (%d mappings failed)" % bad))
sys.exit(1 if bad else 0)
