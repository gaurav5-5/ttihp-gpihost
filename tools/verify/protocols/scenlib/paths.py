"""paths.py: locations used by the protocol suite, all derived from this file's place in the repository, plus the
import set-up for the toolchain (tools/gpihost) and the protocol checkers (models/).

Outside the repository the suite needs only the PDK, found through the environment variables PDK_ROOT and PDK
(the Tiny Tapeout convention): the SRAM macro's simulation models are read from
$PDK_ROOT/$PDK/libs.ref/sg13cmos5l_sram/verilog.
"""
import os
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))     # tools/verify/protocols
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))          # repository root
RTL = os.path.join(ROOT, "src")
TOOLS = os.path.join(ROOT, "tools")
MODELS = os.path.join(HERE, "models")
TB = os.path.join(HERE, "tb")
OUT = os.path.join(HERE, "out")
SIMWORK = os.path.join(OUT, "sim")
VECTORS = os.path.join(OUT, "vectors")
ARCH = {
    "K16": os.path.join(TOOLS, "gpihost", "arch", "N16_K16.json"),
    "K8": os.path.join(TOOLS, "gpihost", "arch", "N16_K8.json"),
}


def sram_verilog_dir():
    """Directory of the SRAM macro simulation models; stops with a one-line message if PDK_ROOT / PDK are not set."""
    root, pdk = os.environ.get("PDK_ROOT"), os.environ.get("PDK")
    if not root or not pdk:
        sys.exit("set PDK_ROOT and PDK (for example PDK=ihp-sg13cmos5l) to find the SRAM simulation models")
    d = os.path.join(root, pdk, "libs.ref", "sg13cmos5l_sram", "verilog")
    if not os.path.isdir(d):
        sys.exit("SRAM simulation models not found in %s (check PDK_ROOT and PDK)" % d)
    return d


def setup_imports():
    """Put the toolchain package (tools/gpihost) and the protocol checkers (models/) on sys.path."""
    if TOOLS not in sys.path:
        sys.path.insert(0, TOOLS)
    if MODELS not in sys.path:
        sys.path.insert(0, MODELS)
