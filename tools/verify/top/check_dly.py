#!/usr/bin/env python3
"""check_dly.py: count the hand-placed hold-delay cells (sg13cmos5l_dlygate4sd3_1) and the SRAM macro instance in a
flat Verilog netlist: the elaborated RTL (run_top_checks.sh) or the netlist of a layout run, where the flow must have
kept every delay cell (RSZ_DONT_TOUCH_RX "u_wdr_dly").

Usage: check_dly.py <netlist.v> [--expect N]     (N: delay cells expected, default 148)
Exit 0 if there is exactly one RM_IHPSG13_1P_256x32_c2_bm_bist instance and N delay cells, 1 otherwise.
"""
import argparse
import re
import sys


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("netlist")
    ap.add_argument("--expect", type=int, default=148)
    args = ap.parse_args()
    with open(args.netlist) as fh:
        txt = fh.read()
    # instances only: the cell name at the start of a line, followed by an instance name
    dly = re.findall(r"^\s*sg13cmos5l_dlygate4sd3_1\s+\S", txt, re.M)
    sram = re.findall(r"^\s*RM_IHPSG13_1P_256x32_c2_bm_bist\s+\S", txt, re.M)
    print("dlygate4sd3_1 instances %d (expected %d), RM_IHPSG13_1P_256x32_c2_bm_bist instances %d (expected 1)"
          % (len(dly), args.expect, len(sram)))
    if len(sram) != 1 or len(dly) != args.expect:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
