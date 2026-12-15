#!/usr/bin/env python3
"""run_mutants_top.py: planted-fault check of the chip top src/project.v.

Each fault is one text replacement in a copy of src/project.v. The copy sits in its own small tree
(out/mut/<id>/ with src/, info.yaml, test/ and the tools the checks need), and two check sets run on that tree:
  static      run_top_checks.sh: lint, elaboration, delay-cell count, and the test bench test/tb_xinit.v
  simulation  the cocotb test of test/ (make -B)
A fault is "killed by simulation" when tb_xinit.v (mode TB_LCLR=1 or TB_LCLR=0) or the cocotb test fails, "killed
by a static check only" when only lint or the elaboration and cell-count check fails, and "survived" when every
check passes. A replacement that does not occur exactly once, or a copy that does not compile, is an error of this
script, not a kill. The tree without a fault runs first and must pass everything.

Usage: tools/verify/top/run_mutants_top.py [-j N] [ID-REGEX]
  -j N       faults run in parallel (default 4)
  ID-REGEX   run only the faults whose id matches (whole id, extended regular expression)
One line per fault, then "mutants: ..."; exit 0 only if no fault survived and none was in error.
Needs on PATH: what run_top_checks.sh and the cocotb test need (verilator, iverilog, vvp, make, python3 with cocotb,
yowasp-yosys or yosys). No PDK. Outputs: tools/verify/top/out/mut/ (deleted at the start of each run).
The ids are local table keys; the text beside each id says what the fault breaks.
"""
import argparse
import concurrent.futures
import glob
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
WORK = os.path.join(HERE, "out", "mut")

# ---------------------------------------------------------------- part 1: the faults
# (id, what the fault breaks, text in src/project.v, its replacement). The text must occur exactly once.
N = "\n"
MUTANTS = [
    # host link and configuration bridge
    ("H01", "host frame and data input pins swapped",
     ".pin_frm(ui_in[6]), .pin_din(ui_in[7]),", ".pin_frm(ui_in[7]), .pin_din(ui_in[6]),"),
    ("H02", "host data and interrupt output pins swapped",
     ".pin_dout(uo_out[6]), .pin_irq(uo_out[7]),", ".pin_dout(uo_out[7]), .pin_irq(uo_out[6]),"),
    ("H03", "host link never sees the attention request of the bridge",
     ".reg_rdata(reg_rdata)," + N + "        .irq_att(irq_att)", ".reg_rdata(reg_rdata)," + N + "        .irq_att(1'b0)"),
    ("H04", "write-data stage of the absent engine E1 is built",
     "5'b11101", "5'b11111"),
    ("H05", "write-data stage of engine E0 is not built",
     "5'b11101", "5'b11100"),
    ("H06", "busy bits of the SRAM engines never reach the status registers",
     ".busy({2'b00, sram_busy}),", ".busy(4'b0000),"),
    ("H07", "status read of the RX shift registers shows the TX words",
     ".e_rxsr(eng_rx_word)", ".e_rxsr(eng_tx_word)"),
    ("H08", "pin inputs never reach the status registers",
     ".pi(pi), .bx_bo(bx_bo),", ".pi(14'd0), .bx_bo(bx_bo),"),
    # pin matrix
    ("P01", "the six input pins are rotated by one",
     ".uio_in(uio_in), .pin_in(ui_in[5:0]),", ".uio_in(uio_in), .pin_in({ui_in[4:0], ui_in[5]}),"),
    ("P02", "the eight bidirectional inputs are rotated by one",
     ".uio_in(uio_in), .pin_in(ui_in[5:0]),", ".uio_in({uio_in[6:0], uio_in[7]}), .pin_in(ui_in[5:0]),"),
    ("P03", "pin matrix configuration is never written",
     ".cfg_we(pm_we), .cfg_addr(cfg_addr[5:0]), .cfg_wdata(cfg_wdata),",
     ".cfg_we(1'b0), .cfg_addr(cfg_addr[5:0]), .cfg_wdata(cfg_wdata),"),
    ("P04", "pin matrix is left out of the clear sweep after reset",
     ".cfg_clr((LCLR != 0) ? pm_clr : 1'b0),", ".cfg_clr(1'b0),"),
    ("P05", "registered engine outputs and output enables swapped",
     ".e_pout_d(e_pout_d), .e_poe_d(e_poe_d),", ".e_pout_d(e_poe_d), .e_poe_d(e_pout_d),"),
    ("P06", "unregistered engine output enables tied off",
     ".e_pout(e_pout), .e_poe(e_poe),", ".e_pout(e_pout), .e_poe(12'd0),"),
    ("P07", "LUT block outputs never reach the pin matrix",
     ".bo(bx_bo), .pi(pi), .e_s(e_s)", ".bo(8'd0), .pi(pi), .e_s(e_s)"),
    ("P08", "pin matrix address bit 5 dropped: the filter-bypass word 0xE20 lands on in_sel word 0",
     ".cfg_we(pm_we), .cfg_addr(cfg_addr[5:0]), .cfg_wdata(cfg_wdata),",
     ".cfg_we(pm_we), .cfg_addr({1'b0, cfg_addr[4:0]}), .cfg_wdata(cfg_wdata),"),
    # stream FIFOs
    ("F01", "host can never push a TX word",
     ".tx_push(tx_push), .host_wdata(cfg_wdata),", ".tx_push(3'd0), .host_wdata(cfg_wdata),"),
    ("F02", "host can never pop an RX word",
     ".rx_pop(rx_pop), .fifo_flush(fifo_flush), .pipe_cfg(pipe_cfg),",
     ".rx_pop(3'd0), .fifo_flush(fifo_flush), .pipe_cfg(pipe_cfg),"),
    ("F03", "FIFO flush never happens",
     ".rx_pop(rx_pop), .fifo_flush(fifo_flush), .pipe_cfg(pipe_cfg),",
     ".rx_pop(rx_pop), .fifo_flush(3'd0), .pipe_cfg(pipe_cfg),"),
    ("F04", "engine to engine pipes are always off",
     ".rx_pop(rx_pop), .fifo_flush(fifo_flush), .pipe_cfg(pipe_cfg),",
     ".rx_pop(rx_pop), .fifo_flush(fifo_flush), .pipe_cfg(6'd0),"),
    ("F05", "engines can never push an RX word",
     ".eng_rx_push(e_rx_push), .eng_rx_word(eng_rx_word),", ".eng_rx_push(3'd0), .eng_rx_word(eng_rx_word),"),
    ("F06", "engines can never pull a TX word",
     ".eng_tx_pull(e_tx_pull), .eng_tx_word(eng_tx_word),", ".eng_tx_pull(3'd0), .eng_tx_word(eng_tx_word),"),
    # peer inputs
    ("R01", "default peer input takes the other neighbour's flag",
     "2'd0:    peer_in[pe] = e_flag0[(pe + 2) % 3];", "2'd0:    peer_in[pe] = e_flag0[(pe + 1) % 3];"),
    ("R02", "peer selection 2 takes the broadcast LUT output",
     "2'd2:    peer_in[pe] = bx_bo[pe];", "2'd2:    peer_in[pe] = bx_bo[3];"),
    ("R03", "peer selection 3 takes the engine's own LUT output",
     "default: peer_in[pe] = bx_bo[3];", "default: peer_in[pe] = bx_bo[pe];"),
    # engine E0 and its slot table
    ("A01", "E0 never runs",
     ".c_run_in(blk_run[ge]), .soft_rst(soft_rst[ge]), .wdr_in(wdr_bus),",
     ".c_run_in(1'b0), .soft_rst(soft_rst[ge]), .wdr_in(wdr_bus),"),
    ("A02", "E0 ignores its soft reset",
     ".c_run_in(blk_run[ge]), .soft_rst(soft_rst[ge]), .wdr_in(wdr_bus),",
     ".c_run_in(blk_run[ge]), .soft_rst(1'b0), .wdr_in(wdr_bus),"),
    ("A03", "E0 latches take the write data of the absent engine E1",
     "wire [31:0] wdr_bus = (ge == 0) ? e0_wdr : e1_wdr;", "wire [31:0] wdr_bus = (ge == 0) ? e1_wdr : e0_wdr;"),
    ("A04", "E0 sees no pin",
     ".s(e_s[4*ge +: 4]),", ".s(4'd0),"),
    ("A05", "E0 outputs and output enables swapped",
     ".pout(e_pout[4*ge +: 4]), .poe(e_poe[4*ge +: 4]),", ".pout(e_poe[4*ge +: 4]), .poe(e_pout[4*ge +: 4]),"),
    ("A06", "E0 registered outputs and output enables swapped",
     ".pout_d(e_pout_d[4*ge +: 4]), .poe_d(e_poe_d[4*ge +: 4]),",
     ".pout_d(e_poe_d[4*ge +: 4]), .poe_d(e_pout_d[4*ge +: 4]),"),
    ("A07", "E0 never sees its FIFO ready",
     ".fifo_ready(eng_fifo_ready[ge]), .tx_word(eng_tx_word[32*ge +: 32]),",
     ".fifo_ready(1'b0), .tx_word(eng_tx_word[32*ge +: 32]),"),
    ("A08", "E0 sends the TX word of E2",
     ".fifo_ready(eng_fifo_ready[ge]), .tx_word(eng_tx_word[32*ge +: 32]),",
     ".fifo_ready(eng_fifo_ready[ge]), .tx_word(eng_tx_word[64 +: 32]),"),
    ("A09", "E0 peer input tied to 0",
     ".peer_in(peer_in[ge]),", ".peer_in(1'b0),"),
    ("A10", "E0 TX pull and RX push strobes swapped",
     ".tx_pull(e_tx_pull[ge]), .rx_push(e_rx_push[ge]),", ".tx_pull(e_rx_push[ge]), .rx_push(e_tx_pull[ge]),"),
    ("A11", "E0 core configuration is never written",
     ".cfg_we(blk_we[ge]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata)," + N + "                .fifo_ready",
     ".cfg_we(1'b0), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata)," + N + "                .fifo_ready"),
    ("A12", "E0 slot table never sees run",
     ".c_run(blk_run[ge]),", ".c_run(1'b0),"),
    ("A13", "E0 slot table is never written",
     ".cfg_we(blk_we[ge]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata)," + N + "                .rq_hi",
     ".cfg_we(1'b0), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata)," + N + "                .rq_hi"),
    ("A14", "E0 table lookup request never reaches the slot table",
     ".c_tlu(tlu), .c_tlu_addr(tlu_addr),", ".c_tlu(1'b0), .c_tlu_addr(tlu_addr),"),
    ("A15", "E0 never gets a table lookup answer",
     ".tlu_vld(t_vld), .tlu_word(t_word)", ".tlu_vld(1'b0), .tlu_word(t_word)"),
    ("A16", "E0 slot table believes it always has the SRAM",
     ".rq_gnt(rq_gnt[ge]), .m_dout(m_dout),", ".rq_gnt(1'b1), .m_dout(m_dout),"),
    ("A17", "E0 core is left out of the clear sweep after reset",
     ".LF16(0), .LC(1), .LCLR(LCLR), .A6(1),", ".LF16(0), .LC(1), .LCLR(0), .A6(1),"),
    # the place of the absent engine E1
    ("N01", "busy bit of the absent engine stuck at 1",
     "assign sram_busy[1]       = 1'b0;", "assign sram_busy[1]       = 1'b1;"),
    ("N02", "absent engine asks for the SRAM all the time, low priority",
     "assign rq_lo[1]           = 1'b0;", "assign rq_lo[1]           = 1'b1;"),
    ("N03", "absent engine asks for the SRAM all the time, high priority",
     "assign rq_hi[1]           = 1'b0;", "assign rq_hi[1]           = 1'b1;"),
    ("N04", "flag of the absent engine stuck at 1",
     "assign e_flag0[1]         = 1'b0;", "assign e_flag0[1]         = 1'b1;"),
    ("N05", "absent engine pushes an RX word every clock",
     "assign e_rx_push[1]       = 1'b0;", "assign e_rx_push[1]       = 1'b1;"),
    ("N06", "registered output enables of the absent engine stuck at 1",
     "assign e_poe_d[7:4]       = 4'd0;", "assign e_poe_d[7:4]       = 4'd15;"),
    # SRAM arbiter and macro
    ("S01", "SRAM write and read enables swapped",
     ".m_men(m_men), .m_wen(m_wen), .m_ren(m_ren),", ".m_men(m_men), .m_wen(m_ren), .m_ren(m_wen),"),
    ("S02", "SRAM never enabled",
     ".A_CLK(clk), .A_MEN(m_men),", ".A_CLK(clk), .A_MEN(1'b0),"),
    ("S03", "SRAM address bit 0 stuck at 0",
     ".A_ADDR(m_addr), .A_DIN(m_din),", ".A_ADDR({m_addr[7:1], 1'b0}), .A_DIN(m_din),"),
    ("S04", "SRAM bit mask ignored, every write is a full word",
     ".A_DOUT(m_dout), .A_BM(m_bm),", ".A_DOUT(m_dout), .A_BM(32'hFFFF_FFFF),"),
    # engine E2
    ("B01", "E2 runs with the run bit of E0",
     ".c_run_in(blk_run[2]), .soft_rst(soft_rst[2]),", ".c_run_in(blk_run[0]), .soft_rst(soft_rst[2]),"),
    ("B02", "E2 ignores its soft reset",
     ".c_run_in(blk_run[2]), .soft_rst(soft_rst[2]),", ".c_run_in(blk_run[2]), .soft_rst(1'b0),"),
    ("B03", "E2 sees the pins of E0",
     ".s(e_s[11:8]),", ".s(e_s[3:0]),"),
    ("B04", "E2 registered outputs and output enables swapped",
     ".pout_d(e_pout_d[11:8]), .poe_d(e_poe_d[11:8]),", ".pout_d(e_poe_d[11:8]), .poe_d(e_pout_d[11:8]),"),
    ("B05", "E2 is written with the write strobe of the LUT block",
     ".cfg_we(blk_we[2]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .wdr_in(e2_wdr),",
     ".cfg_we(blk_we[3]), .cfg_addr(cfg_addr), .cfg_wdata(cfg_wdata), .wdr_in(e2_wdr),"),
    ("B06", "E2 sends the TX word of E0",
     ".fifo_ready(eng_fifo_ready[2]), .tx_word(eng_tx_word[95:64]),",
     ".fifo_ready(eng_fifo_ready[2]), .tx_word(eng_tx_word[31:0]),"),
    ("B07", "E2 never sees its FIFO ready",
     ".fifo_ready(eng_fifo_ready[2]), .tx_word(eng_tx_word[95:64]),",
     ".fifo_ready(1'b0), .tx_word(eng_tx_word[95:64]),"),
    ("B08", "E2 peer input tied to 0",
     ".peer_in(peer_in[2]),", ".peer_in(1'b0),"),
    ("B09", "E2 is never reset",
     "u_e2 (" + N + "        .clk(clk), .rst_n(rst_n),", "u_e2 (" + N + "        .clk(clk), .rst_n(1'b1),"),
    ("B10", "E2 is left out of the clear sweep after reset",
     "ce_eng_lat #(.SA(E2_SA), .LCLR(LCLR),", "ce_eng_lat #(.SA(E2_SA), .LCLR(0),"),
    # event registers and LUT block
    ("L01", "match event never reaches the LUT block",
     "match2_q[re]  <= e_match2[re];", "match2_q[re]  <= 1'b0;"),
    ("L02", "TX pull event register takes the RX push strobe",
     "tx_pull_q[re] <= e_tx_pull[re];", "tx_pull_q[re] <= e_rx_push[re];"),
    ("L03", "RX push event never reaches the LUT block",
     "rx_push_q[re] <= e_rx_push[re];", "rx_push_q[re] <= 1'b0;"),
    ("L04", "event registers ignore the soft reset",
     "if (soft_rst[re]) begin", "if (1'b0) begin"),
    ("L05", "RX available bits of E0 and E2 swapped",
     "{|rx_cnt[8:6], |rx_cnt[5:3], |rx_cnt[2:0]};", "{|rx_cnt[2:0], |rx_cnt[5:3], |rx_cnt[8:6]};"),
    ("L06", "RX available and TX empty swapped on the way to the LUT block",
     "rx_avail[ge], tx_empty[ge], e_flag0[ge],", "tx_empty[ge], rx_avail[ge], e_flag0[ge],"),
    ("L07", "LUT block runs with the run bit of E2",
     ".bx_run(blk_run[3]), .soft_rst(soft_rst[3]),", ".bx_run(blk_run[2]), .soft_rst(soft_rst[3]),"),
    ("L08", "LUT block ignores its soft reset",
     ".bx_run(blk_run[3]), .soft_rst(soft_rst[3]),", ".bx_run(blk_run[3]), .soft_rst(1'b0),"),
    ("L09", "LUT block is written with the write strobe of E2",
     ".cfg_we(blk_we[3]), .cfg_addr(cfg_addr),", ".cfg_we(blk_we[2]), .cfg_addr(cfg_addr),"),
    ("L10", "LUT block sees no engine signal",
     ".pi(pi), .eng(bx_eng), .bo(bx_bo),", ".pi(pi), .eng(30'd0), .bo(bx_bo),"),
    ("L11", "LUT block sees no pin",
     ".pi(pi), .eng(bx_eng), .bo(bx_bo),", ".pi(14'd0), .eng(bx_eng), .bo(bx_bo),"),
    ("L12", "LUT block is left out of the clear sweep after reset",
     "bx_block #(.STORE(BX_STORE), .LCLR(LCLR)) u_bx (", "bx_block #(.STORE(BX_STORE), .LCLR(0)) u_bx ("),
]

# ---------------------------------------------------------------- part 2: one tree, one fault, its checks
TOP_FILES = ("run_top_checks.sh", "make_smoke_trace.py", "make_path_traces.py", "check_dly.py", "cells_bb.v")
TEST_FILES = ("Makefile", "tb.v", "test.py", "hostlib.py", "test_paths.py", "tb_xinit.v", "smoke.trace", "smoke_e0.trace")
STEP_TIMEOUT = 1200   # seconds of wall clock for one check set of one tree


def make_tree(mid, old, new):
    """Build out/mut/<mid>/ and apply the replacement to its src/project.v. Returns (tree, error text or None)."""
    tree = os.path.join(WORK, mid)
    os.makedirs(os.path.join(tree, "tools", "verify"))
    shutil.copy(os.path.join(ROOT, "info.yaml"), tree)
    shutil.copytree(os.path.join(ROOT, "src"), os.path.join(tree, "src"))
    os.makedirs(os.path.join(tree, "test"))
    for name in TEST_FILES + tuple(sorted(glob.glob1(os.path.join(ROOT, "test"), "paths_*.trace"))):
        shutil.copy(os.path.join(ROOT, "test", name), os.path.join(tree, "test"))
    shutil.copytree(os.path.join(ROOT, "test", "models"), os.path.join(tree, "test", "models"))
    os.symlink(os.path.join(ROOT, "tools", "gpihost"), os.path.join(tree, "tools", "gpihost"))
    os.makedirs(os.path.join(tree, "tools", "verify", "top"))
    for name in TOP_FILES:
        shutil.copy(os.path.join(HERE, name), os.path.join(tree, "tools", "verify", "top"))
    if old is not None:
        path = os.path.join(tree, "src", "project.v")
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
        if text.count(old) != 1:
            return tree, "text occurs %d times in src/project.v, not once" % text.count(old)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text.replace(old, new))
    return tree, None


def run_static(tree):
    """run_top_checks.sh of the tree. Returns (failed static checks, failed tb_xinit modes, error text or None)."""
    try:
        proc = subprocess.run(["bash", os.path.join(tree, "tools", "verify", "top", "run_top_checks.sh")],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=STEP_TIMEOUT)
    except subprocess.TimeoutExpired:
        return [], ["tb_xinit (no end after %d s)" % STEP_TIMEOUT], None
    with open(os.path.join(tree, "top_checks.log"), "w", encoding="utf-8") as fh:
        fh.write(proc.stdout)
    static, sim = [], []
    seen = 0
    for line in proc.stdout.splitlines():
        if not (line.startswith("PASS  ") or line.startswith("FAIL  ")):
            continue
        seen += 1
        if line.startswith("PASS  "):
            continue
        what = line[6:]
        m = re.match(r"tb_xinit (\w+):.*\(compile exit (\d+),", what)
        if m:
            if m.group(2) != "0":
                return static, sim, "tb_xinit does not compile (top_checks.log)"
            sim.append("tb_xinit " + m.group(1))
        else:
            static.append(what.split(":")[0].split(" (")[0])
    if seen == 0:
        return static, sim, "run_top_checks.sh printed no result line (top_checks.log)"
    return static, sim, None


def run_cocotb(tree):
    """The cocotb test of the tree. Returns (failed test names, error text or None)."""
    tdir = os.path.join(tree, "test")
    env = dict(os.environ)
    env.pop("GATES", None)
    env.pop("DESIGN", None)
    try:
        proc = subprocess.run(["make", "-B"], cwd=tdir, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, timeout=STEP_TIMEOUT)
    except subprocess.TimeoutExpired:
        return ["cocotb test (no end after %d s)" % STEP_TIMEOUT], None
    with open(os.path.join(tree, "cocotb.log"), "w", encoding="utf-8") as fh:
        fh.write(proc.stdout)
    xml = os.path.join(tdir, "results.xml")
    if not os.path.isfile(xml):
        return [], "the cocotb test wrote no results.xml (cocotb.log)"
    with open(xml, encoding="utf-8") as fh:
        text = fh.read()
    failed = []
    for case in re.findall(r"<testcase\b.*?(?:/>|</testcase>)", text, flags=re.S):
        if "<failure" in case or "<error" in case:
            name = re.search(r'\bname="([^"]*)"', case)
            failed.append("cocotb " + (name.group(1) if name else "test"))
    if "<testcase" not in text:
        return [], "results.xml holds no test case (cocotb.log)"
    return failed, None


def run_one(mid, old, new):
    """Returns (verdict, detail): verdict is SIM, STATIC, SURVIVED or ERROR."""
    tree, err = make_tree(mid, old, new)
    if err is None:
        static, sim, err = run_static(tree)
    if err is None:
        cocotb, err = run_cocotb(tree)
    if err is not None:
        return "ERROR", err
    sim = sim + cocotb
    shutil.rmtree(os.path.join(tree, "test", "sim_build"), ignore_errors=True)
    if sim:
        return "SIM", ", ".join(sim + static)
    if static:
        return "STATIC", ", ".join(static)
    return "SURVIVED", "every check passes"

# ---------------------------------------------------------------- part 3: all faults and the report


LABEL = {"SIM": "KILLED-SIM   ", "STATIC": "KILLED-STATIC", "SURVIVED": "SURVIVED     ", "ERROR": "ERROR        "}


def main():
    ap = argparse.ArgumentParser(description="Planted-fault check of the chip top src/project.v.")
    ap.add_argument("-j", type=int, default=4, metavar="N", help="faults run in parallel (default 4)")
    ap.add_argument("id_regex", nargs="?", default=".*", help="run only the faults whose whole id matches")
    args = ap.parse_args()
    for tool in ("bash", "make", "verilator", "iverilog", "vvp", "cocotb-config"):
        if shutil.which(tool) is None:
            print("missing %s: put it on PATH" % tool)
            return 2
    ids = [m[0] for m in MUTANTS]
    if len(set(ids)) != len(ids):
        print("the fault table has a repeated id")
        return 2
    chosen = [m for m in MUTANTS if re.fullmatch(args.id_regex, m[0])]
    if not chosen:
        print("no fault id matches '%s'" % args.id_regex)
        return 2
    shutil.rmtree(WORK, ignore_errors=True)
    os.makedirs(WORK)

    verdict, detail = run_one("base", None, None)
    print("%s base  the tree without a fault: %s" % (LABEL[verdict], detail), flush=True)
    if verdict != "SURVIVED":
        print("the tree without a fault must pass every check; no fault was run")
        return 1

    count = {"SIM": 0, "STATIC": 0, "SURVIVED": 0, "ERROR": 0}
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.j)) as pool:
        futures = [(m, pool.submit(run_one, m[0], m[2], m[3])) for m in chosen]
        for m, fut in futures:
            verdict, detail = fut.result()
            count[verdict] += 1
            print("%s %-4s  %s: %s" % (LABEL[verdict], m[0], m[1], detail), flush=True)
            if verdict in ("SIM", "STATIC"):
                shutil.rmtree(os.path.join(WORK, m[0]), ignore_errors=True)
    shutil.rmtree(os.path.join(WORK, "base"), ignore_errors=True)
    print("mutants: %d killed by simulation, %d by a static check only, %d survived, %d in error, of %d"
          % (count["SIM"], count["STATIC"], count["SURVIVED"], count["ERROR"], len(chosen)))
    if count["SURVIVED"] or count["ERROR"]:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
