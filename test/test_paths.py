# SPDX-License-Identifier: Apache-2.0
"""Path tests of the GPIHost chip top (tt_um_gaurav5_5_gpihost), driven and checked only on the Tiny Tapeout pins.

The smoke test (test.py) shows that the chip works. These tests look at the wiring of the top level: each one plays a
trace file (test/paths_*.trace, written by tools/verify/top/make_path_traces.py from the cycle model of the chip in
tools/gpihost) and fails on the first wire that does not carry what the model says. The format of the trace files is
described in hostlib.py. The tests use no signal inside the design, so they run on the RTL and on the gate-level
netlist (GATES=yes) alike.

  test_path_events   host status words, input pins, FIFO counts of the absent engine E1, event nets of the LUT block
  test_path_peers    the four peer input selections of the engines, the flag of the absent engine E1
  test_path_pads     the output and output enable of the absent engine E1 on the pin matrix
  test_path_reset    the soft reset of every block and the hard reset with the clear sweep
  test_path_drive    the outputs and output enables of E0 on the pins, the E0 slot table seeing run
  test_path_lookup   a table lookup of E0 (the slot table request path)
"""

import os

import cocotb

from hostlib import play_path_trace

HERE = os.path.dirname(os.path.abspath(__file__))


async def run_trace(dut, name):
    errors = await play_path_trace(dut, os.path.join(HERE, "paths_%s.trace" % name))
    assert not errors, "%d check(s) failed in paths_%s.trace: %s" % (len(errors), name, "; ".join(errors[:6]))


@cocotb.test()
async def test_path_events(dut):
    await run_trace(dut, "events")


@cocotb.test()
async def test_path_peers(dut):
    await run_trace(dut, "peers")


@cocotb.test()
async def test_path_pads(dut):
    await run_trace(dut, "pads")


@cocotb.test()
async def test_path_reset(dut):
    await run_trace(dut, "reset")


@cocotb.test()
async def test_path_drive(dut):
    await run_trace(dut, "drive")


@cocotb.test()
async def test_path_lookup(dut):
    await run_trace(dut, "lookup")


@cocotb.test()
async def test_path_control(dut):
    await run_trace(dut, "control")
