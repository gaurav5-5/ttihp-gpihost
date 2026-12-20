#!/usr/bin/env python3
"""run_uart_rtl.py FRAMES.hex [--no-rtl] : run the UART example on the Python model and on the RTL, and compare.

FRAMES.hex is the output of `python3 -m gpihost.cli pack docs/examples/uart.json`.
The script uses the scenario library of tools/verify/protocols: the same frames and the same
pin stimulus go to the model (gpmodel.GPIHostOracle) and to the RTL of src/ (Icarus Verilog),
and the two runs are compared on every pin in every clock.
  transmit: three TX FIFO words are loaded before the start; E0 sends them on O8 (uo_out[0]).
  receive : the UART reference generator of the suite drives three other bytes into P8 (ui_in[0]),
            with a glitch before them and a frame with a low stop bit after them; E2 must push
            exactly the three good bytes.
Needs iverilog and vvp on PATH, and PDK_ROOT and PDK in the environment (SRAM simulation model).
Run from the repository root. Exit status 0 when every check passes.
"""
import os
import sys
from fractions import Fraction

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
sys.path.insert(0, os.path.join(ROOT, "tools", "verify", "protocols"))
from scenlib import golden, paths, run  # noqa: E402
from scenlib.scenario import Scenario, gpmodel  # noqa: E402

paths.setup_imports()
import uart as uart_model  # noqa: E402  (tools/verify/protocols/models/uart.py)

BAUD = 115200
SEND = [0x47, 0x50, 0x49]    # "GPI": E0 transmits these
RECV = [0x6F, 0x6B, 0x21]    # "ok!": E2 receives these
NCLK = 32000


def decode_tx(res):
    """Bytes on O8, decoded by the reference UART checker from the first clock the line is high."""
    ev = [(t, "tx", v) for (t, v) in res.bus("U0") if t > 0]
    g = uart_model.check_uart(ev, data_bits=8, baud=BAUD, t_end_ns=res.t_end())
    return g.bytes, g.ok


def main(path, use_rtl):
    with open(path) as fh:
        frames = [bytes.fromhex(line) for line in fh.read().split()]
    # TX FIFO words go in before the soft reset and the run frame (the last two frames)
    push = [gpmodel.block_load_frame(0x38C0, bytes([b, 0, 0, 0])) for b in SEND]
    frames = frames[:-2] + push + frames[-2:]

    # P8: a 2 us low pulse (a glitch), three good frames, then ten low bit times (a frame whose stop bit is low)
    bit_ns = Fraction(10**9, BAUD)
    good = golden.ev_from_uart_model(uart_model.gen_uart(RECV, data_bits=8, baud=BAUD, idle_ns=100000))
    t_bad = max(t for t, _v in good) + int(14 * bit_ns)
    stim_ev = [(20000, 0), (22000, 1)] + good + [(t_bad, 0), (t_bad + int(10 * bit_ns), 1)]
    sc = Scenario(name="tutorial_uart", title="UART 8N1 tutorial: TX on E0, RX on E2", clk_ns=Fraction(20),
                  nclk=NCLK, engines={}, in_sel={}, ext={"P8": stim_ev}, idle={"P8": 1})
    stim = sc.stimulus()

    runs = [run.run_model(sc, frames=frames, stim=stim)]
    if use_rtl:
        runs.append(run.run_rtl(sc, frames=frames, stim=stim))
    ok = True
    for res in runs:
        tx, tx_ok = decode_tx(res)
        rx = [w >> 24 for w in res.fifo_words(2)]
        good = tx_ok and tx == SEND and rx == RECV and res.ovf == 0
        ok = ok and good
        print("%-5s O8 decodes to %s | E2 RX FIFO %s -> bytes %s | status %08X | %s" % (
            res.source, " ".join("%02X" % b for b in tx), " ".join("%08X" % w for w in res.fifo_words(2)),
            " ".join("%02X" % b for b in rx), res.status, "ok" if good else "FAILED"))
    if use_rtl:
        n, bad, fifo_eq = run.compare(runs[0], runs[1])
        print("model == rtl: %d of %d clocks differ, FIFO words equal: %s" % (n, NCLK, fifo_eq))
        for line in bad:
            print("  " + line)
        ok = ok and n == 0 and fifo_eq
    print("uart example, model%s: %s" % (" and RTL" if use_rtl else " only", "ok" if ok else "FAILED"))
    return 0 if ok else 1


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 1:
        sys.exit("usage: run_uart_rtl.py FRAMES.hex [--no-rtl]")
    sys.exit(main(args[0], "--no-rtl" not in sys.argv))
