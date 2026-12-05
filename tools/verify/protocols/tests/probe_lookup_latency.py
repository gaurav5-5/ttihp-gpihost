#!/usr/bin/env python3
"""probe_lookup_latency.py: model-vs-RTL probe for the table lookup latency. Runs spi_target_lookup.pdl (E0) with SCK at
`period` ns (argument, default 80 = 4 clocks: the reply's first bit is driven 2 clocks after the lookup) on the Python
chip model and on the RTL harness and prints the clock-by-clock differences. Not a protocol scenario: at this SCK the
4-edge pin reaction already breaks SPI timing; the point is only whether model and RTL agree."""
import os
import sys
from fractions import Fraction

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from scenlib import golden, run  # noqa: E402
from scenlib.scenario import Scenario  # noqa: E402

period = int(sys.argv[1]) if len(sys.argv) > 1 else 80
cmds = [0x3C, 0xC2]
st = golden.spi_stim(cmds, period, t0=2000)
t_last = max(t for p in st.values() for (t, _v) in p)
sc = Scenario(name="probe_lookup_%dns" % period, title="lookup latency probe", clk_ns=Fraction(20),
              nclk=int((t_last + 2000) / 20), engines={0: "programs/spi_target_lookup.pdl"},
              in_sel={0: ["P8", "P9", "P10", "0"]}, uio={"P0": {"src": "E0.3", "oe": "eng"}},
              ext={"P8": st["cs"], "P9": st["sclk"], "P10": st["mosi"]},
              idle={"P8": 1, "P9": 0, "P10": 0, "P0": 1}, tx_init={0: [0xA5000000] * len(cmds)})
m = run.run_model(sc)
r = run.run_rtl(sc)
n, bad, fifo_eq = run.compare(m, r)
print("SCK period %d ns: %d clocks differ, fifo equal %s" % (period, n, fifo_eq))
for b in bad:
    print("  " + b)
print("RESULT: %s" % ("SAME" if n == 0 and fifo_eq else "DIFFERENT"))
