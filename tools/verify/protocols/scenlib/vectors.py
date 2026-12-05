"""vectors.py: write one scenario's vectors (the interface a pin-level replay of the chip top reads).

vectors/<name>/
  frames.hex     host frames in order, one frame per line, hex bytes as gpmodel builds them (frame format and check byte rules of the host link).
                 The last line is the run REG_WRITE 0x03; clock 0 of pins.txt is the first clock in which the run bit
                 is 1 at the engines (see README.txt for the alignment rule).
  pins.txt       one line per clock k after a header line; columns (hex):
                   clock    k
                   ext_uio  the external drivers of uio[7:0] in cycle k (1 = released / high)
                   ui_in    ui_in[5:0] driven in cycle k (bits 6, 7 are the host link and are not part of the run)
                   uio_in   the level on uio[7:0] in cycle k (wired-AND pads: ext & chip; other pads: chip if oe else ext)
                   uio_out  expected uio_out after edge k
                   uio_oe   expected uio_oe after edge k
                   uo_out   expected uo_out[5:0] after edge k
                 pins.txt.gz instead when the run is longer than 200000 clocks (same content, gzip).
  fifo.txt       expected RX FIFO words in the order the host reads them: "engine word clock" (clock = when the
                 drain read it; drain period in meta.json), last line "S status_E50 ovf_reg07" after the final drain.
  clock_ns.txt   the clock period in ns
  meta.json      wired mask, idle levels, drain period, pre-run idle clocks, pin roles, source of the expected values
  result.txt     the checks that were run and their results
  README.txt     what the scenario shows and which protocol behaviour and chip features it covers
"""
import gzip
import json
import os

from . import paths


def write(sc, res, frames, checks_txt, extra_meta=None):
    d = os.path.join(paths.VECTORS, sc.name)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "frames.hex"), "w") as fh:
        for f in frames:
            fh.write(f.hex() + "\n")
    big = len(res.rows) > 200000
    pins_plain = os.path.join(d, "pins.txt")
    pins_gz = pins_plain + ".gz"
    for stale in (pins_plain, pins_gz):
        if os.path.exists(stale):
            os.remove(stale)
    lines = ["clock ext_uio ui_in uio_in uio_out uio_oe uo_out\n"]
    for k, r in enumerate(res.rows):
        lines.append("%d %02x %02x %02x %02x %02x %02x\n" % (k, res.ext_uio[k], res.ext_ui[k], r[0], r[1], r[2], r[3]))
    if big:
        with gzip.open(pins_gz, "wt") as fh:
            fh.writelines(lines)
    else:
        with open(pins_plain, "w") as fh:
            fh.writelines(lines)
    with open(os.path.join(d, "fifo.txt"), "w") as fh:
        fh.write("# engine word clock\n")
        for e, w, k in res.fifo:
            fh.write("%d %08x %d\n" % (e, w, k))
        fh.write("S %08x %02x\n" % (res.status, res.ovf))
    with open(os.path.join(d, "clock_ns.txt"), "w") as fh:
        fh.write("%s\n" % float(sc.clk_ns))
    meta = {
        "name": sc.name,
        "title": sc.title,
        "clock_ns": float(sc.clk_ns),
        "nclk": sc.nclk,
        "wired_uio_mask": "%02x" % sc.wired_mask(),
        "idle": {p: sc.idle_level(p) for p in ["P%d" % i for i in range(14)]},
        "drain_period_clocks": sc.drain,
        "pre_run_idle_clocks": 16,
        "engines": {str(e): f for e, f in sc.engines.items()},
        "bx": sc.bx,
        "pipe_cfg": sc.pipe_cfg,
        "filt_bypass": "%04x" % sc.filt_bypass,
        "expected_values_from": res.source,
        "pins_file": "pins.txt.gz" if big else "pins.txt",
    }
    if extra_meta:
        meta.update(extra_meta)
    with open(os.path.join(d, "meta.json"), "w") as fh:
        json.dump(meta, fh, indent=1, default=str)
        fh.write("\n")
    with open(os.path.join(d, "result.txt"), "w") as fh:
        fh.write(checks_txt)
    with open(os.path.join(d, "README.txt"), "w") as fh:
        fh.write(sc.readme.strip() + "\n\n")
        fh.write("Covers: " + sc.spec.strip() + "\n\n")
        fh.write("Alignment: apply frames.hex in order (wait for busy 0, REG 0x04 = 0, before the soft reset and before the\n"
                 "run frame), keep the pads at the idle levels of meta.json, then send the last frame (REG_WRITE 0x03).\n"
                 "pins.txt clock 0 is the first clock in which the run bit is 1 at the blocks (blk_run). On the chip top\n"
                 "that clock follows the end of the run frame by the host link's fixed latency; find it once from the\n"
                 "first expected output change, or from the IRQ completion pulse.\n")
        for n in sc.notes:
            fh.write("\nNote: " + n + "\n")
    return d
