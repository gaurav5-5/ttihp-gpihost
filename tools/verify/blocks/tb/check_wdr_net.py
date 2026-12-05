#!/usr/bin/env python3
"""check_wdr_net.py: structural check that every latch word reads the shell's staged write data.

The latch words (ce_lword) are open in the first half of the clock after a write; their data must come from the
shell's write-data stage (wdr_in), never from the live bus cfg_wdata, or a write would rely on a timing path that the
constraints do not check. The script elaborates each block with yosys (proc + flatten, ce_lword kept as a cell) and checks
that every bit of every ce_lword input d is a bit of the port wdr_in, in:
  ce_core at the E2 settings (SA=5, A6=0) and at the E0/E1 settings (SA=6, A6=1), ce_slotlat (SA=5), and bx_block
  (STORE=1) for every bx_block.v given with --bx.

Usage: check_wdr_net.py --rtl RTL_DIR --work WORK_DIR [--bx LABEL=PATH/bx_block.v ...]
yosys is found on PATH as yowasp-yosys or yosys. WORK_DIR must be readable by yosys (YoWASP cannot read /tmp).
Prints one PASS/FAIL line per block and a final "RESULT: PASS (0 errors)" or "RESULT: FAIL (n errors)".
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile


def check_module(work, yosys, top, params, sources):
    with tempfile.TemporaryDirectory(dir=work, prefix="wdrchk.") as td:
        bbpath = os.path.join(td, "icg_bb.v")
        with open(bbpath, "w") as f:
            f.write("(* blackbox *) module sg13cmos5l_lgcp_1(output GCLK, input CLK, input GATE); endmodule\n")
        jpath = os.path.join(td, "elab.json")
        ys = os.path.join(td, "elab.ys")
        lines = ["read_verilog %s %s" % (bbpath, " ".join(os.path.abspath(s) for s in sources))]
        if params:
            lines.append("chparam %s %s" % (params, top))
        lines += [
            "hierarchy -check -top %s" % top,
            "proc",
            "setattr -mod -set keep_hierarchy 1 *ce_lword*",
            "flatten",
            "opt_clean",
            "write_json %s" % jpath,
        ]
        with open(ys, "w") as f:
            f.write("\n".join(lines) + "\n")
        res = subprocess.run([yosys, "-q", ys], capture_output=True, text=True)
        if res.returncode != 0:
            return ["yosys failed on %s: %s" % (top, res.stderr.strip()[:300])]
        with open(jpath) as f:
            data = json.load(f)
    mod = data["modules"][top]
    wdr_bits = set(mod["ports"]["wdr_in"]["bits"])
    bad = []
    nwords = 0
    for cname, c in mod["cells"].items():
        if "ce_lword" not in c["type"]:
            continue
        nwords += 1
        for idx, b in enumerate(c["connections"]["d"]):
            if b not in wdr_bits:
                bad.append("%s.%s.d[%d] driven by non-wdr_in bit %s" % (top, cname, idx, b))
    if nwords == 0:
        bad.append("%s: found 0 ce_lword instances" % top)
    return bad


ap = argparse.ArgumentParser()
ap.add_argument("--rtl", required=True)
ap.add_argument("--work", required=True)
ap.add_argument("--bx", action="append", default=[])
args = ap.parse_args()
yosys = shutil.which("yowasp-yosys") or shutil.which("yosys")
if not yosys:
    print("check_wdr_net.py: no yosys on PATH (install yowasp-yosys or yosys)")
    print("RESULT: FAIL (1 errors)")
    sys.exit(1)
rtl = os.path.abspath(args.rtl)
os.makedirs(args.work, exist_ok=True)
cells = [os.path.join(rtl, x) for x in ("ce_wcfg.v", "ce_lgate.v", "ce_lword.v", "ce_wreg.v")]
core = [os.path.join(rtl, "ce_core.v")] + cells + [os.path.join(rtl, x) for x in ("ce_lutcell.v", "lfsr_unit.v", "runlen_unit.v", "match_row.v")]
bxc = [os.path.join(rtl, "bx_cell.v"), os.path.join(rtl, "bx_wreg.v")] + cells
allp = "-set A1 1 -set A2 1 -set A3 1 -set A4 1 -set A5 1 -set LC 1 -set WEXT 1"
checks = [
    ("ce_core(E2)", "ce_core", "-set SA 5 -set A6 0 " + allp, core),
    ("ce_core(E0)", "ce_core", "-set SA 6 -set A6 1 " + allp, core),
    ("ce_slotlat", "ce_slotlat", "-set SA 5 -set LCLR 1", [os.path.join(rtl, "ce_slotlat.v")] + cells),
]
for spec in args.bx:
    label, path = spec.split("=", 1)
    checks.append(("bx_block(%s)" % label, "bx_block", "-set STORE 1", [os.path.abspath(path)] + bxc))
errs = []
for label, top, params, srcs in checks:
    bad = check_module(os.path.abspath(args.work), yosys, top, params, srcs)
    if bad:
        errs.extend(bad)
        print("FAIL %s: %s" % (label, bad[0]))
    else:
        print("PASS %s: all ce_lword.d bits connect to wdr_in" % label)
if errs:
    print("RESULT: FAIL (%d errors)" % len(errs))
    sys.exit(1)
print("RESULT: PASS (0 errors)")
