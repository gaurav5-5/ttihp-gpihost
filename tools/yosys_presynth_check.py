#!/usr/bin/env python3
"""yosys_presynth_check.py: reproduce, in about a second, the Yosys check that stops the LibreLane flow at step
`Checker.YosysSynthChecks` ("N Yosys check errors found"), BEFORE a hardening run is launched.

The flow runs read_verilog (Verilog-2005 front end), hierarchy, proc, then `check`, and the step fails when `check` reports
any problem (the report is runs/<tag>/06-yosys-synthesis/reports/pre_synth_chk.rpt). Stage-0 area scripts do not run that
check, so a design can pass them and still stop the flow. This script runs the same sequence with YoWASP yosys.

Usage: yosys_presynth_check.py <working-copy> [--keep]
  <working-copy> holds info.yaml (top_module, source_files) and src/ (config.json is read for the SRAM macro libraries).
Exit status: 0 no problem found, 1 problems found (the warnings are printed), 2 bad arguments or yosys failed.
The warnings are printed; the full log is kept as presynth_check.log in the current directory only with --keep.
Needs PDK_ROOT (and PDK, default ihp-sg13cmos5l) and yowasp-yosys or yosys. Do not run it from /tmp with YoWASP yosys
(it cannot read /tmp). Nothing is written in the working copy.
Not part of the flow; it does not replace the flow's own check."""
import json
import os
import glob
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

STD_REL = "libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib"


def find_pdk():
    """The PDK directory: $PDK_ROOT/$PDK, or the single version of it in a ciel store under $PDK_ROOT."""
    root = os.environ.get("PDK_ROOT")
    name = os.environ.get("PDK", "ihp-sg13cmos5l")
    if not root:
        return None, "PDK_ROOT is not set (the directory that holds %s/, or a ciel store)" % name
    direct = os.path.join(root, name)
    if os.path.isdir(direct):
        return direct, None
    found = sorted(glob.glob(os.path.join(root, "ciel", "*", "versions", "*", name)))
    if len(found) == 1:
        return found[0], None
    return None, "no single %s under PDK_ROOT=%s (%d found); point PDK_ROOT at the directory that holds it" % (name, root, len(found))


def find_yosys():
    """yowasp-yosys or yosys: beside this Python first (a virtual environment), then on PATH."""
    for name in ("yowasp-yosys", "yosys"):
        beside = os.path.join(os.path.dirname(sys.executable), name)
        if os.path.isfile(beside):
            return beside
        onpath = shutil.which(name)
        if onpath:
            return onpath
    return None


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    keep = "--keep" in sys.argv
    if len(args) != 1:
        print(__doc__)
        return 2
    PDK, why = find_pdk()
    if PDK is None:
        print(why)
        return 2
    STD = os.path.join(PDK, STD_REL)
    YOSYS = find_yosys()
    if YOSYS is None:
        print("neither yowasp-yosys nor yosys found beside this Python or on PATH")
        return 2
    wc = os.path.realpath(args[0])
    info = yaml.safe_load(open(os.path.join(wc, "info.yaml")))["project"]
    top = info["top_module"]
    srcs = [os.path.join(wc, "src", f) for f in info["source_files"]]
    libs = [STD]
    cfg = json.load(open(os.path.join(wc, "src", "config.json")))
    for mac in (cfg.get("MACROS") or {}).values():
        for pat, files in (mac.get("lib") or {}).items():
            if "_typ_" in pat:
                libs += [f.replace("pdk_dir::", PDK + "/") for f in files]
    # the .ys script goes to the current directory (YoWASP yosys cannot read /tmp)
    ys = ["read_liberty -lib %s" % l for l in libs]
    ys += ["read_verilog -DSYNTHESIS %s" % s for s in srcs]
    ys += ["hierarchy -check -top %s" % top, "proc", "check"]
    fd, path = tempfile.mkstemp(suffix=".ys", dir=os.getcwd())
    with os.fdopen(fd, "w") as f:
        f.write("\n".join(ys) + "\n")
    log = os.path.join(os.getcwd(), "presynth_check.log")
    try:
        rc = subprocess.run([YOSYS, "-q", "-l", log, path]).returncode
    finally:
        os.unlink(path)
    if rc != 0:
        print("yosys failed (exit %d); see %s" % (rc, log))
        return 2
    txt = open(log, errors="replace").read()
    m = re.search(r"Found and reported (\d+) problems", txt)
    n = int(m.group(1)) if m else -1
    print("top=%s sources=%d problems=%d" % (top, len(srcs), n))
    for line in txt.splitlines():
        if line.startswith("Warning:") or line.startswith("ERROR"):
            print("  " + line)
    if not keep:
        os.unlink(log)
    return 0 if n == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
