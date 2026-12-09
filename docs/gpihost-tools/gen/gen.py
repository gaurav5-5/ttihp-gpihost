#!/usr/bin/env python3
"""gen.py: run the real GPIHost tools and write the include files of the reference manual.

Called by build.sh with PYTHONPATH set to a snapshot copy of tools/gpihost. Every listing of tool output, every
encoded word, every help text, every diagnostic text and the checksum table in the manual comes from here.
Any unexpected tool failure raises and stops the build.
"""
import argparse
import hashlib
import io
import re
import json
import os
import shutil
import struct
import subprocess
import sys
import contextlib

from gpihost import gpasm, bxmap, gpmodel, cli

AP = argparse.ArgumentParser()
AP.add_argument("--repo", required=True)
AP.add_argument("--snap", required=True)
AP.add_argument("--examples", required=True)
AP.add_argument("--out", required=True)
ARGS = AP.parse_args()
ARGS.snap = os.path.abspath(ARGS.snap)
OUT = ARGS.out
EX = ARGS.examples
REPO = ARGS.repo
PY = sys.executable
ARCH = {
    "K16": os.path.join(ARGS.snap, "gpihost", "arch", "N16_K16.json"),
    "K8": os.path.join(ARGS.snap, "gpihost", "arch", "N16_K8.json"),
}
WORK = os.path.join(OUT, "work")
os.makedirs(WORK, exist_ok=True)


def w(name, text):
    with open(os.path.join(OUT, name), "w") as fh:
        fh.write(text)


def tex(s):
    s = str(s)
    rep = {"\\": r"\textbackslash{}", "{": r"\{", "}": r"\}", "_": r"\_", "%": r"\%", "&": r"\&", "#": r"\#",
           "$": r"\$", "^": r"\textasciicircum{}", "~": r"\textasciitilde{}"}
    return "".join(rep.get(c, c) for c in s)


def run(cmd, cwd=None, expect=0):
    env = dict(os.environ)
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, env=env)
    if expect is not None and r.returncode != expect:
        sys.stderr.write("gen.py: command failed (%d): %s\n%s\n%s\n" % (r.returncode, " ".join(cmd), r.stdout, r.stderr))
        sys.exit(1)
    return r


def wrap(text, width=96):
    out = []
    for ln in text.splitlines():
        while len(ln) > width:
            out.append(ln[:width])
            ln = "  " + ln[width:]
        out.append(ln)
    return "\n".join(out) + "\n"


# ---------------------------------------------------------------- 1. checksums of the tool snapshot
rows = []
snapdir = os.path.join(ARGS.snap, "gpihost")
for root, dirs, files in os.walk(snapdir):
    dirs[:] = sorted(d for d in dirs if d != "__pycache__" and not d.startswith("."))
    for f in sorted(files):
        p = os.path.join(root, f)
        rel = "tools/gpihost/" + os.path.relpath(p, snapdir)
        rows.append((rel, p))
lines = []
for rel, p in rows:
    with open(p, "rb") as fh:
        data = fh.read()
    h = hashlib.sha256(data).hexdigest()
    lines.append(r"\texttt{\footnotesize %s} & \texttt{\footnotesize %s\newline %s} & %d \\" % (tex(rel), h[:32], h[32:], len(data)))
w("checksums.tex", "\n".join(lines) + "\n")
w("checksums_count.tex", str(len(rows)))

# ---------------------------------------------------------------- 2. help texts
helps = [
    ("help_cli.txt", [PY, "-m", "gpihost.cli", "--help"]),
    ("help_asm.txt", [PY, "-m", "gpihost.cli", "asm", "--help"]),
    ("help_bxmap.txt", [PY, "-m", "gpihost.cli", "bxmap", "--help"]),
    ("help_pack.txt", [PY, "-m", "gpihost.cli", "pack", "--help"]),
    ("help_gpasm.txt", [PY, os.path.join(ARGS.snap, "gpihost", "gpasm.py"), "--help"]),
    ("help_bxmapmod.txt", [PY, os.path.join(ARGS.snap, "gpihost", "bxmap.py"), "--help"]),
]
for name, cmd in helps:
    r = run(cmd)
    w(name, wrap(r.stdout))

# ---------------------------------------------------------------- 3. decoders (from the ce_core header layout)
ACTN = {v: k for k, v in gpasm.ACT.items()}
SIDEN = {v: k for k, v in gpasm.SIDE.items()}


def dec_slot(lo):
    ch = [(lo >> (5 * i)) & 0x1F for i in range(4)]
    return "ch=%s tset=%d start=%d rep=%d repmode=%d" % (
        ",".join(str(c) for c in ch), (lo >> 20) & 7, (lo >> 23) & 7, (lo >> 26) & 0x1F, (lo >> 31) & 1)


def dec_char(v):
    return " ".join("E%d:%s" % (i, ACTN[(v >> (3 * i)) & 7]) for i in range(4))


def dec_tset(v):
    return "period-1=%d e1=%d e2=%d e3=%d ps=%d" % (v & 0x3F, (v >> 6) & 0x3F, (v >> 12) & 0x3F, (v >> 18) & 0x3F,
                                                    (v >> 24) & 3)


def dec_row(v, sa):
    return "next=%d pol=%d cond=%d any=%d scope=%d act=%d en=%d win=%d a6=%d" % (
        v & ((1 << sa) - 1), (v >> sa) & 1, (v >> (sa + 1)) & 0xF, (v >> (sa + 5)) & 1,
        (v >> (sa + 6)) & ((1 << sa) - 1), (v >> (2 * sa + 6)) & 7, (v >> (2 * sa + 9)) & 1,
        (v >> (2 * sa + 10)) & 3, (v >> (2 * sa + 12)) & 1)


REGN = {0x240: "ctrl", 0x241: "thr", 0x242: "match1 value", 0x243: "match1 mask", 0x244: "match2 value",
        0x245: "match2 mask", 0x246: "lfsr poly", 0x247: "lfsr init", 0x248: "lfsr residue", 0x249: "lfsr width",
        0x24A: "runlen", 0x24B: "mode", 0x24D: "tlu base"}


def decode(addr, v, sa):
    if addr < 0x100:
        return "slot %d low: %s" % (addr, dec_slot(v))
    if addr < 0x200:
        return "slot %d next = %d" % (addr - 0x100, v)
    if addr < 0x218:
        return "char %d: %s" % (addr - 0x200, dec_char(v))
    if 0x220 <= addr < 0x228:
        return "timing set %d: %s" % (addr - 0x220, dec_tset(v))
    if 0x230 <= addr < 0x240:
        return "row %d: %s" % (addr - 0x230, dec_row(v, sa))
    if addr in REGN:
        return REGN[addr]
    if 0x250 <= addr < 0x256:
        return "cell %d: tt=0x%04X sel a,b,c,d=%d,%d,%d,%d" % (addr - 0x250, v & 0xFFFF, (v >> 16) & 0xF,
                                                             (v >> 20) & 0xF, (v >> 24) & 0xF, (v >> 28) & 0xF)
    if 0x300 <= addr <= 0x3FF:
        return "raw SRAM word %d" % (addr - 0x300)
    return "?"


def word_table(wmap, sa, name):
    rows = []
    for a in sorted(wmap):
        v = wmap[a]
        if v == 0 and not (a < 0x100 and a == 0):
            continue
        rows.append(r"\texttt{0x%03X} & \texttt{0x%08X} & {\footnotesize %s} \\" % (a, v, tex(decode(a, v, sa))))
    w(name, "\n".join(rows) + "\n")


def read(name):
    with open(os.path.join(EX, name)) as fh:
        return fh.read()


# ---------------------------------------------------------------- 4. assembler examples
m_tog = gpasm.assemble(read("toggle_e2.pdl"), engine_id=2)
word_table(m_tog, 5, "tog_words.tex")
w("tog_count.tex", "%d" % len(m_tog))
m_tx = gpasm.assemble(read("uart_tx.pdl"), engine_id=0)
word_table(m_tx, 6, "uarttx_words.tex")
w("uarttx_count.tex", "%d" % len(m_tx))
m_rx = gpasm.assemble(read("uart_rx.pdl"), engine_id=0)
word_table(m_rx, 6, "uartrx_words.tex")
m_tx_sparse = gpasm.assemble(read("uart_tx.pdl"), engine_id=0, full_image=False)
w("uarttx_sparse_count.tex", "%d" % len(m_tx_sparse))
# cfg file through the CLI
shutil.copy(os.path.join(EX, "uart_tx.pdl"), WORK)
shutil.copy(os.path.join(EX, "toggle_e2.pdl"), WORK)
run([PY, "-m", "gpihost.cli", "asm", "uart_tx.pdl", "-o", "uart_tx.cfg", "-e", "0"], cwd=WORK)
with open(os.path.join(WORK, "uart_tx.cfg")) as fh:
    cfg = fh.read().splitlines()
w("uarttx_cfg_head.txt", "\n".join(cfg[:6]) + "\n...\n" + "\n".join(cfg[-3:]) + "\n")
w("uarttx_cfg_lines.tex", str(len(cfg)))
run([PY, "-m", "gpihost.cli", "asm", "toggle_e2.pdl", "-o", "toggle_e2.cfg", "-e", "2"], cwd=WORK)
with open(os.path.join(WORK, "toggle_e2.cfg")) as fh:
    tcfg = fh.read().splitlines()
w("tog_cfg_lines.tex", str(len(tcfg)))
w("tog_cfg_head.txt", "\n".join(tcfg[:5]) + "\n...\n")

# ---------------------------------------------------------------- 5. smallest example: frames and the model
shutil.copy(os.path.join(EX, "toggle.json"), WORK)
run([PY, "-m", "gpihost.cli", "pack", "toggle.json", "-o", "toggle.hex"], cwd=WORK)
with open(os.path.join(WORK, "toggle.hex")) as fh:
    tframes = [bytes.fromhex(x) for x in fh.read().split()]


def frame_desc(f):
    op = f[0]
    if op == gpmodel.OP_WRITE:
        return "REG\\_WRITE addr 0x%02X data 0x%02X" % (f[1], f[2]) + (" chk 0x%02X" % f[3] if len(f) > 3 else "")
    if op == gpmodel.OP_LOAD:
        a = f[1] | (f[2] << 8)
        n = f[3] | (f[4] << 8)
        return "BLOCK\\_LOAD byte 0x%04X (word 0x%03X), %d bytes = %d words" % (a, a >> 2, n, n // 4)
    return "op 0x%02X" % op


def frame_table(frames, name):
    rows = []
    for i, f in enumerate(frames):
        hx = f.hex().upper()
        if len(hx) > 24:
            hx = hx[:14] + "..." + hx[-4:]
        rows.append(r"%d & \texttt{%s} & %d & %s \\" % (i + 1, hx, len(f), frame_desc(f)))
    w(name, "\n".join(rows) + "\n")


frame_table(tframes, "tog_frames.tex")
w("tog_nframes.tex", str(len(tframes)))
sim = gpmodel.GPIHostOracle(arch_path=ARCH["K16"], fast_pad=1)
resp = [sim.apply_host_frame(f) for f in tframes]
w("tog_resp.tex", " ".join("\\texttt{%s}" % r.hex().upper() for r in resp))
trace = [sim.step() & 1 for _ in range(12)]
w("tog_trace.tex", " ".join(str(x) for x in trace))

# ---------------------------------------------------------------- 6. CRC, frames, status decoder
w("crc_check.tex", "0x%04X" % gpmodel.crc16_ccitt_false(b"123456789"))
ex_frames = [
    ("reg_write_frame(0x00, 0x04)", gpmodel.reg_write_frame(0x00, 0x04)),
    ("reg_write_frame(0x03, 0x05)", gpmodel.reg_write_frame(0x03, 0x05)),
    ("reg_read_frame(0x05)", gpmodel.reg_read_frame(0x05)),
    ("block_load_frame(0x38C0, bytes([0x41,0,0,0]))", gpmodel.block_load_frame(0x38C0, bytes([0x41, 0, 0, 0]))),
    ("block_read_frame(0x3940, 4)", gpmodel.block_read_frame(0x3940, 4)),
]
w("frame_examples.txt", "".join(">>> gpmodel.%s.hex(' ')\n'%s'\n" % (c, f.hex(" ")) for c, f in ex_frames))
st = gpmodel.decode_e50_status(0x5100190A)
w("e50_example.txt", ">>> gpmodel.decode_e50_status(0x5100190A)\n" + wrap(repr(st), 90))
ev, tend = gpmodel.gen_trace(gpmodel.reg_read_frame(0x03), n=4, t0=0)
w("trace_example.txt", ">>> ev, t = gpmodel.gen_trace(gpmodel.reg_read_frame(0x03), n=4)\n>>> ev\n" +
  wrap(repr(ev), 90) + ">>> t\n%d\n" % tend)

# oracle answers for the four opcodes
o = gpmodel.GPIHostOracle(arch_path=ARCH["K16"])
ans = [
    ("REG_READ 0x00 (divider)", gpmodel.reg_read_frame(0x00)),
    ("REG_WRITE 0x03 = 0x00, good check byte", gpmodel.reg_write_frame(0x03, 0x00)),
    ("REG_WRITE 0x03 = 0x00, bad check byte", bytes([0x01, 0x03, 0x00, 0x00])),
    ("REG_READ 0x01 after the bad frame", gpmodel.reg_read_frame(0x01)),
    ("BLOCK_LOAD TX0 push 0x00000041", gpmodel.block_load_frame(0xE30 * 4, struct.pack("<I", 0x41))),
    ("BLOCK_READ 0xE50 (4 bytes)", gpmodel.block_read_frame(0xE50 * 4, 4)),
    ("unknown opcode 0x7E", bytes([0x7E])),
]
rows = []
for d, f in ans:
    r = o.apply_host_frame(f)
    rows.append(r"%s & \texttt{%s} & \texttt{%s} \\" % (tex(d), f.hex(" ").upper(), r.hex(" ").upper()))
w("oracle_answers.tex", "\n".join(rows) + "\n")

# ---------------------------------------------------------------- 7. LUT mapper examples (both fabrics)
pm = bxmap.parse_pins(os.path.join(EX, "selxor.pins"))
w("selxor_pm.txt", ">>> bxmap.parse_pins('selxor.pins')\n" + wrap(repr(pm), 90))
for k in ("K16", "K8"):
    od = os.path.join(WORK, "bx_" + k)
    if os.path.exists(od):
        shutil.rmtree(od)
    os.makedirs(od)
    wm = bxmap.compile_verilog([os.path.join(EX, "selxor.v")], "selxor", pm, ARCH[k], peer_sel=0, outdir=od)
    with open(ARCH[k]) as fh:
        arch = json.load(fh)
    rows = []
    for a in sorted(wm):
        v = wm[a]
        if v == 0:
            continue
        if a < 0x100:
            sw = arch["SW"]
            d = "cell %d (level %d, column %d): tt=0x%04X sel=%s" % (
                a, arch["cells"][a]["lvl"], arch["cells"][a]["col"], v & 0xFFFF,
                ",".join(str((v >> (16 + sw * p)) & ((1 << sw) - 1)) for p in range(4)))
        elif a < 0x120:
            kk = a - 0x100
            d = "lane %d = select %d (%s)" % (kk, v, arch["ext"][v] if v < arch["E"] else
                                              "q of cell %d" % arch["lane_src"][kk][v - arch["E"]])
        elif a < 0x128:
            d = "output bo%d = select %d (q of cell %d)" % (a - 0x120, v, arch["out_src"][a - 0x120][v])
        else:
            d = "peer\\_sel"
        rows.append(r"\texttt{0x%03X} & \texttt{0x%08X} & {\footnotesize %s} \\" % (a, v, tex(d).replace("\\textbackslash{}\\_", "\\_")))
    w("selxor_%s.tex" % k, "\n".join(rows) + "\n")
    with open(os.path.join(od, "map.json")) as fh:
        w("selxor_%s_map.tex" % k, "\\texttt{%s}" % tex(fh.read().strip()))
    w("selxor_%s_n.tex" % k, str(len(wm)))
    with open(os.path.join(od, "yosys.log")) as fh:
        ylog = fh.read()
    cells = [ln.strip() for ln in ylog.splitlines() if "$lut" in ln or "$_DFF_PN" in ln]
    w("selxor_%s_stat.txt" % k, "\n".join(sorted(set(cells))) + "\n")
    w("selxor_%s_files.txt" % k, "\n".join(sorted(os.listdir(od))) + "\n")

# CLI bxmap
shutil.copy(os.path.join(EX, "selxor.v"), WORK)
shutil.copy(os.path.join(EX, "selxor.pins"), WORK)
run([PY, "-m", "gpihost.cli", "bxmap", "--arch", ARCH["K8"], "--top", "selxor", "--pins", "selxor.pins",
     "-o", "selxor_k8.bcfg", "selxor.v"], cwd=WORK)
with open(os.path.join(WORK, "selxor_k8.bcfg")) as fh:
    b = fh.read().splitlines()
w("selxor_bcfg_lines.tex", str(len(b)))

# ---------------------------------------------------------------- 8. full bitstream
for f in ("full.json", "uart_tx.pdl", "toggle_e2.pdl", "selxor.v"):
    shutil.copy(os.path.join(EX, f), WORK)
run([PY, "-m", "gpihost.cli", "pack", "full.json", "-o", "full.hex"], cwd=WORK)
with open(os.path.join(WORK, "full.hex")) as fh:
    fframes = [bytes.fromhex(x) for x in fh.read().split()]
frame_table(fframes, "full_frames.tex")
w("full_nframes.tex", str(len(fframes)))
w("full_nbytes.tex", str(sum(len(f) for f in fframes)))
sim = gpmodel.GPIHostOracle(arch_path=ARCH["K16"], fast_pad=1)
fresp = [sim.apply_host_frame(f) for f in fframes]
w("full_allok.tex", "all %d answers are \\texttt{A5}" % len(fresp) if all(r == b"\xa5" for r in fresp)
  else "NOT all answers are A5: " + " ".join(r.hex() for r in fresp))
# push one byte into the E0 TX FIFO and watch uo_out[0]
r = sim.apply_host_frame(gpmodel.block_load_frame(0xE30 * 4, struct.pack("<I", 0x55)))
edges = []
prev = None
for t in range(6000):
    v = sim.step() & 1
    if v != prev:
        edges.append((t, v))
        prev = v
w("full_edges.tex", ", ".join("%d$\\to$%d" % (t, v) for t, v in edges[:14]))
st_resp = sim.apply_host_frame(gpmodel.block_read_frame(0xE50 * 4, 4))
stw = struct.unpack("<I", st_resp[:4])[0]
w("full_status.txt", ">>> r = sim.apply_host_frame(gpmodel.block_read_frame(0xE50 * 4, 4))\n>>> r.hex(' ')\n'%s'\n"
  ">>> gpmodel.decode_e50_status(0x%08X)\n%s" % (st_resp.hex(" "), stw, wrap(repr(gpmodel.decode_e50_status(stw)), 90)))

# ---------------------------------------------------------------- 9. assembler diagnostics (real messages)
BASE = "timing T period=8\nchar C e0=d1\n"
cases = [
    ("unknown statement", 0, "frob 1\n"),
    ("operand without =", 0, "ctrl pre\n"),
    ("ctrl out of range", 0, "ctrl pre=5000\n"),
    ("thr out of range", 0, "thr 64\n"),
    ("bad number", 0, "thr eight\n"),
    ("lfsr width", 0, "lfsr width=17 poly=0x7\n"),
    ("missing required key", 0, "lfsr poly=0x7\n"),
    ("runlen limit", 0, "runlen limit=16\n"),
    ("unknown operand key", 0, "ctrl pre=1 bogus=7\n"),
    ("flag operand out of range", 0, BASE + "slot A timing=T rep=forever\nrow scope=A when=fifo pol=2 goto=A\n"),
    ("tlu base 0 or 1", 0, "tlu base=0 bytes=\"%s\"\n" % " ".join(["00"] * 256)),
    ("tlu base", 0, "tlu base=4 bytes=\"00\"\n"),
    ("tlu size", 0, "tlu base=2 bytes=\"00 01 02\"\n"),
    ("tlu base 3 with 256 bytes", 0, "tlu base=3 bytes=\"%s\"\n" % " ".join(["00"] * 256)),
    ("tlu without data", 0, "tlu base=2\n"),
    ("tlu on E2", 2, "tlu base=2 bytes=\"00\"\n"),
    ("do=lookup on E2", 2, BASE + "slot A timing=T rep=forever\nrow scope=A when=bitcnt goto=A do=lookup\n"),
    ("timing period", 0, "timing T period=65\n"),
    ("timing event", 0, "timing T period=8 e1=64\n"),
    ("ninth timing set", 0, "".join("timing T%d period=8\n" % i for i in range(9))),
    ("unknown action", 0, "char C e0=drive\n"),
    ("25th character", 0, "".join("char C%d e0=d1\n" % i for i in range(24))),
    ("unknown wire", 0, "cell X fn=\"a\" a=s9\n"),
    ("cell index", 0, "cell X fn=\"a\" a=s0 at=6\n"),
    ("cell expression syntax", 0, "cell X fn=\"a and\" a=s0\n"),
    ("cell expression call", 0, "cell X fn=\"int(a)\" a=s0\n"),
    ("duplicate timing set", 0, "timing T period=8\ntiming T period=10\n"),
    ("duplicate character", 0, "char hold e0=d1\n"),
    ("duplicate slot", 0, BASE + "slot A timing=T rep=forever\nslot A timing=T rep=forever\n"),
    ("unknown timing set", 0, "slot A timing=Q rep=forever\n"),
    ("unknown character", 0, BASE + "slot A timing=T rep=forever s0=ZZ\n"),
    ("slot too short (MINSLOT)", 0, "timing T period=5\nslot A timing=T\n"),
    ("lookup target slot < 9 clocks", 0, "timing T period=6\nslot A timing=T next=A\nrow scope=A when=bitcnt goto=A do=lookup\n"),
    ("slot entered by a row too short", 0, "timing L period=20\ntiming S period=8\nslot I timing=L rep=forever\nslot A timing=S next=I\nrow scope=I when=fifo goto=A\n"),
    ("rep out of range", 0, BASE + "slot A timing=T rep=32\n"),
    ("unknown next slot", 0, BASE + "slot A timing=T next=B\n"),
    ("start line not allowed", 0, BASE + "slot A timing=T start=residue\n"),
    ("start on cell 4 or 5", 0, BASE + "cell X fn=\"a\" a=s0 at=4\nslot A timing=T start=c:X\n"),
    ("unknown cell", 0, BASE + "slot A timing=T rep=forever\nrow scope=A when=c:Q goto=A\n"),
    ("too many slots on E2", 2, "timing T period=1\n" + "".join("slot S%d timing=T\n" % i for i in range(33))),
    ("unknown row scope", 0, BASE + "slot A timing=T rep=forever\nrow scope=B when=fifo goto=A\n"),
    ("unknown side action", 0, BASE + "slot A timing=T rep=forever\nrow scope=A when=fifo goto=A do=jump\n"),
    ("unknown window", 0, BASE + "slot A timing=T rep=forever\nrow scope=A when=fifo goto=A window=late\n"),
    ("17th row", 0, BASE + "slot A timing=T rep=forever\n" + "row scope=A when=fifo goto=A\n" * 17),
]
rows = []
for title, eng, src in cases:
    try:
        gpasm.assemble(src, engine_id=eng)
        msg, kind = "(accepted, no error)", "-"
    except gpasm.AsmError as e:
        msg, kind = str(e), "AsmError"
    except Exception as e:  # noqa: BLE001 - the manual records what escapes
        msg, kind = "%s: %s" % (type(e).__name__, e), type(e).__name__
    rows.append(r"%s & E%d & \texttt{%s} & \texttt{\footnotesize %s} \\" % (tex(title), eng, tex(kind), tex(msg)))
try:
    gpasm.Assembler(engine_id=3)
except gpasm.AsmError as e:
    rows.append(r"engine id & 3 & \texttt{AsmError} & \texttt{\footnotesize %s} \\" % tex(str(e)))
w("asm_diag.tex", "\n".join(rows) + "\n")

# CLI behaviour on an assembler error
with open(os.path.join(WORK, "short.pdl"), "w") as fh:
    fh.write("timing T period=5\nslot A timing=T\n")
r1 = run([PY, os.path.join(ARGS.snap, "gpihost", "gpasm.py"), "short.pdl", "short.cfg"], cwd=WORK, expect=None)
r2 = run([PY, "-m", "gpihost.cli", "asm", "short.pdl", "-o", "short.cfg"], cwd=WORK, expect=None)
w("cli_err.txt", "$ python3 tools/gpihost/gpasm.py short.pdl short.cfg\n%s(exit status %d)\n\n"
  "$ python3 -m gpihost.cli asm short.pdl -o short.cfg\n%s(exit status %d)\n"
  % (r1.stderr, r1.returncode, r2.stderr, r2.returncode))

# ---------------------------------------------------------------- 10. mapper diagnostics (real messages)
VM = {
    "comb.v": "module comb(input wire clk, input wire rst_n, input wire a, input wire b, output wire y);\n"
              "  assign y = a & b;\nendmodule\n",
    "noclk.v": "module noclk(input wire c, input wire r, input wire a, output reg y);\n"
               "  always @(posedge c) y <= a;\nendmodule\n",
    "set1.v": "module set1(input wire clk, input wire rst_n, input wire a, output reg y);\n"
              "  always @(posedge clk or negedge rst_n) if (!rst_n) y <= 1'b1; else y <= a;\nendmodule\n",
    "big.v": "module big(input wire clk, input wire rst_n, input wire en, output reg [19:0] c);\n"
             "  always @(posedge clk or negedge rst_n) if (!rst_n) c <= 0; else if (en) c <= c + 1'b1;\nendmodule\n",
    "wide.v": "module wide(input wire clk, input wire rst_n, input wire en, output reg [19:0] c);\n"
              "  always @(posedge clk or negedge rst_n) if (!rst_n) c <= 0; else c <= {c[18:0], en};\nendmodule\n",
    "syntax.v": "module syntax(input wire clk;\nendmodule\n",
}
for n, t in VM.items():
    with open(os.path.join(WORK, n), "w") as fh:
        fh.write(t)
SELX = os.path.join(EX, "selxor.v")
mcases = [
    ("pin not in the fabric (K=8)", [SELX], "selxor", {"in": {"a": "pi12", "b": "pi1", "sel": "pi2", "f": "pi3"},
                                                     "out": {"y": 0, "z": "any"}}, "K8"),
    ("output index out of range", [SELX], "selxor", {"in": {"a": "pi0", "b": "pi1", "sel": "pi2", "f": "pi3"},
                                                   "out": {"y": 9, "z": "any"}}, "K16"),
    ("pin map names a missing port", [SELX], "selxor", {"in": {"q": "pi0"}, "out": {"y": 0}}, "K16"),
    ("unbound input port", [SELX], "selxor", {"in": {"a": "pi0", "b": "pi1"}, "out": {"y": 0}}, "K16"),
    ("combinational output", [os.path.join(WORK, "comb.v")], "comb", {"in": {"a": "pi0", "b": "pi1"},
                                                                    "out": {"y": 0}}, "K16"),
    ("no clk / rst_n ports", [os.path.join(WORK, "noclk.v")], "noclk", {"in": {"a": "pi0"}, "out": {"y": 0}}, "K16"),
    ("output resets to 1", [os.path.join(WORK, "set1.v")], "set1", {"in": {"a": "pi0"}, "out": {"y": 0}}, "K16"),
    ("too many cells", [os.path.join(WORK, "wide.v")], "wide", {"in": {"en": "pi0"}, "out": {}}, "K16"),
    ("too many LUT levels", [os.path.join(WORK, "big.v")], "big", {"in": {"en": "pi0"}, "out": {}}, "K16"),
    ("Verilog syntax error", [os.path.join(WORK, "syntax.v")], "syntax", {"in": {}, "out": {}}, "K16"),
]
rows = []
for title, files, top, pmap, k in mcases:
    try:
        bxmap.compile_verilog(files, top, pmap, ARCH[k], tries=2, iters=2000)
        msg, kind = "(accepted, no error)", "-"
    except bxmap.MapError as e:
        msg, kind = str(e), "MapError"
    except Exception as e:  # noqa: BLE001
        msg, kind = "%s: %s" % (type(e).__name__, e), type(e).__name__
    if "see " in msg and "yosys.log" in msg:
        msg = msg.split("see ")[0] + "see <work dir>/yosys.log"
    rows.append(r"%s & %s & \texttt{%s} & \texttt{\footnotesize %s} \\" % (tex(title), k, tex(kind), tex(msg)))
with open(os.path.join(WORK, "bad.pins"), "w") as fh:
    fh.write("in a pi0\nout y q3\n")
try:
    bxmap.parse_pins(os.path.join(WORK, "bad.pins"))
except bxmap.MapError as e:
    rows.append(r"pin file: output not bo0..bo7/any & - & \texttt{MapError} & \texttt{\footnotesize %s} \\" % tex(str(e)))
with open(os.path.join(WORK, "bad2.pins"), "w") as fh:
    fh.write("inp a pi0\n")
try:
    bxmap.parse_pins(os.path.join(WORK, "bad2.pins"))
except bxmap.MapError as e:
    rows.append(r"pin file: unknown keyword & - & \texttt{MapError} & \texttt{\footnotesize %s} \\" % tex(str(e)))
w("map_diag.tex", "\n".join(rows) + "\n")
os.makedirs(os.path.join(WORK, "exists"), exist_ok=True)
r3 = run([PY, os.path.join(ARGS.snap, "gpihost", "bxmap.py"), "--arch", ARCH["K16"], "--top", "selxor", "--pins", "selxor.pins", "--out", "exists",
          "selxor.v"], cwd=WORK, expect=None)
w("bxmap_exists.txt", "$ python3 tools/gpihost/bxmap.py --arch ... --top selxor --pins selxor.pins --out exists selxor.v\n"
  "%s(exit status %d)\n" % (r3.stderr, r3.returncode))

# ---------------------------------------------------------------- 11. model diagnostics
def _bad_sram_overlap():
    m = dict(gpasm.assemble("timing T period=8\nslot A timing=T rep=forever\n", engine_id=0))
    m[0x301] = 0x5A5A5A5A
    return gpmodel.pack_bitstream(e0=m)


rows = []
for title, fn in [
    ("block_load_frame(0x10000, b'')", lambda: gpmodel.block_load_frame(0x10000, b"")),
    ("block_read_frame(0, 0x10000)", lambda: gpmodel.block_read_frame(0, 0x10000)),
    ("gen_trace(frame, n=0)", lambda: gpmodel.gen_trace(b"\x02\x00", n=0)),
    ("pack_bitstream(e0={..., 0x301: ...})", _bad_sram_overlap),
]:
    try:
        fn()
        msg = "(no error)"
    except Exception as e:  # noqa: BLE001
        msg = "%s: %s" % (type(e).__name__, e)
    rows.append(r"\texttt{%s} & \texttt{\footnotesize %s} \\" % (tex(title), tex(msg)))
w("model_diag.tex", "\n".join(rows) + "\n")

# ---------------------------------------------------------------- 12. resolved-defect checks
out = io.StringIO()
try:
    gpasm.assemble('timing T period=9\nslot A timing=T rep=forever\ntlu base=0 bytes="%s"\n' % " ".join(["5a"] * 256), engine_id=0)
    raise AssertionError("tlu base=0 unexpectedly accepted")
except gpasm.AsmError as e:
    out.write("tlu base=0 -> AsmError: %s\n" % e)
try:
    gpasm.assemble("timing T period=6\nslot A timing=T next=A\nrow scope=A when=bitcnt goto=A do=lookup\n", engine_id=0)
    raise AssertionError("6-clock lookup slot unexpectedly accepted")
except gpasm.AsmError as e:
    out.write("6-clock lookup target -> AsmError: %s\n" % e)
r_miss = run([PY, "-m", "gpihost.cli", "pack", "nonexist.json", "-o", "x.hex"],
             cwd=WORK, expect=None)
out.write("cli pack missing.json -> exit %d: %s\n" % (r_miss.returncode, r_miss.stderr.strip()))
w("resolved_checks.txt", wrap(out.getvalue(), 94))

# ---------------------------------------------------------------- 13. test suite
TESTS = sorted(os.path.join(snapdir, "tests", f) for f in os.listdir(os.path.join(snapdir, "tests")) if f.startswith("test_"))
r = run([PY, "-m", "pytest", "-q", "-p", "no:cacheprovider"] + TESTS, cwd=WORK, expect=None)
last = [ln for ln in r.stdout.splitlines() if ln.strip()][-1]
w("pytest_summary.tex", tex(last))
r = run([PY, "-m", "pytest", "-q", "--collect-only", "-p", "no:cacheprovider"] + TESTS, cwd=WORK, expect=None)
names = [ln.split("::", 1)[1] for ln in r.stdout.splitlines() if "::" in ln]
w("pytest_names.txt", "\n".join(re.sub(r"\[[^\]]*/(arch/[^/\]]+)\]", r"[\1]", n) for n in names) + "\n")
w("pytest_count.tex", str(len(names)))

# ---------------------------------------------------------------- 14. statements of the manual re-checked against the code
import inspect
FACTS = []


def fact(desc, ref, cond):
    FACTS.append((desc, ref, bool(cond)))


A = gpasm.Assembler(0)
fact("E0/E1 default: SA 6, MINSLOT 6, additions A1-A6", "tab:engines", A.sa == 6 and A.minslot == 6 and A.adds == {1, 2, 3, 4, 5, 6})
A = gpasm.Assembler(2)
fact("E2 default: SA 5, MINSLOT 1, additions A1-A5", "tab:engines", A.sa == 5 and A.minslot == 1 and A.adds == {1, 2, 3, 4, 5})
m = gpasm.assemble("ctrl pre=13 msb=1\n", 0)
fact("ctrl word = pre | msb<<12", "fig:ctrl", m[0x240] == 13 | (1 << 12))
m = gpasm.assemble("timing T period=31\n", 0)
fact("timing word holds period-1; e1..e3 default 63", "fig:tset", m[0x220] == 30 | (63 << 6) | (63 << 12) | (63 << 18))
m = gpasm.assemble("char C e0=d1 e3=cmp\n", 0)
fact("character = a0 | a3<<9; character 0 is hold", "fig:char", m[0x201] == 2 | (7 << 9) and m[0x200] == 0)
m = gpasm.assemble("timing T period=8\nslot A timing=T rep=forever\nslot B timing=T rep=3 next=A\n", 0)
fact("slot: rm bit 31, rep [30:26], next defaults to itself", "tab:slotlo", m[0] >> 31 == 1 and (m[1] >> 26) & 31 == 3 and m[0x100] == 0)
m = gpasm.assemble("timing T period=8\nslot A timing=T rep=forever\nrow scope=A when=fifo goto=A do=pull\n", 0)
r0 = m[0x230]
fact("row (SA 6): pol bit 6, cond [10:7], act [20:18], en bit 21", "fig:row6",
     (r0 >> 6) & 1 == 1 and (r0 >> 7) & 15 == 2 and (r0 >> 18) & 7 == 2 and (r0 >> 21) & 1 == 1)
fact("the assembler never writes offset 0x24C", "sec:asmout", 0x24C not in m)
fact("REG_WRITE: 3 bytes below 0x02, else chk = ~(addr^data)", "fig:frw",
     gpmodel.reg_write_frame(3, 5) == bytes([1, 3, 5, (~(3 ^ 5)) & 0xFF]) and len(gpmodel.reg_write_frame(1, 0)) == 3)
fact("CRC-16/CCITT-FALSE of '123456789' is 0x29B1", "sec:frames", gpmodel.crc16_ccitt_false(b"123456789") == 0x29B1)
f = gpmodel.block_load_frame(0x3800, b"\1\2\3\4")
fact("BLOCK_LOAD: address and length low byte first; CRC over whole frame is 0", "fig:frl",
     f[:5] == bytes([0x10, 0, 0x38, 4, 0]) and gpmodel.crc16_ccitt_false(f) == 0)
st = gpmodel.decode_e50_status(0xB2 << 24)
fact("0xE50: run_ctrl [31:28], busy [27:24]", "fig:e50", st["run_ctrl"] == 0xB and st["busy"] == 2)
fr = gpmodel.pack_bitstream(e2=gpasm.assemble("timing T period=1\nslot A timing=T rep=forever\n", 2), pipe_cfg=0x10)
e21 = [x for x in fr if x[0] == 0x10 and (x[1] | x[2] << 8) == 0xE20 * 4]
fact("pack: 0xE21 = pipe_cfg<<16 | 7<<8, after 0xE20 in one frame", "sec:packorder",
     len(e21) == 1 and int.from_bytes(e21[0][9:13], "little") == (0x10 << 16) | (7 << 8))
fact("pack ends with REG_WRITE 0x04 then REG_WRITE 0x03", "sec:packorder", fr[-2][:2] == bytes([1, 4]) and fr[-1][:2] == bytes([1, 3]))
o = gpmodel.GPIHostOracle(arch_path=ARCH["K16"])
fact("model: unknown opcode gives F0, bad check byte gives 3C", "tab:answers",
     o.apply_host_frame(b"\x7e") == b"\xf0" and o.apply_host_frame(bytes([1, 3, 0, 0])) == b"\x3c")
o.apply_host_frame(gpmodel.reg_write_frame(0, 0))
fact("model: divider write of 0 reads back 1", "tab:hostregs", o.apply_host_frame(gpmodel.reg_read_frame(0)) == b"\x01")
a8 = json.load(open(ARCH["K8"]))
a16 = json.load(open(ARCH["K16"]))
fact("K=8: 28 external nets, lane_w 5; K=16: 60, lane_w 6", "tab:ext",
     a8["E"] == 28 and a8["lane_w"] == 5 and a16["E"] == 60 and a16["lane_w"] == 6)
fact("bo0 and bo4 come only from level-0 cells", "sec:placement",
     all(ar["cells"][j]["lvl"] == 0 for ar in (a8, a16) for ob in (0, 4) for j in ar["out_src"][ob]))
sig = inspect.signature(bxmap.compile_verilog).parameters
fact("mapper defaults: 12 tries, 20000 moves, 600 check clocks", "sec:placement",
     sig["tries"].default == 12 and sig["iters"].default == 20000 and sig["verify_cycles"].default == 600)
def _raises_asm(src, **kw):
    try:
        gpasm.assemble(src, 0, **kw)
        return False
    except gpasm.AsmError:
        return True


fact("gpasm: unknown keys raise AsmError", "sec:lex", _raises_asm("thr 4\nctrl pre=1 bogus=7\n"))
fact("gpasm: tlu base 0 and 1 raise AsmError", "sec:sram",
     _raises_asm('timing T period=9\nslot A timing=T rep=forever\ntlu base=0 bytes="%s"\n' % " ".join(["00"] * 256)) and
     _raises_asm('timing T period=9\nslot A timing=T rep=forever\ntlu base=1 bytes="%s"\n' % " ".join(["00"] * 256)))
fact("gpasm: lookup target slot < 9 clocks raises AsmError", "sec:minslot",
     _raises_asm("timing T period=8\nslot A timing=T next=A\nrow scope=A when=bitcnt goto=A do=lookup\n") and
     not _raises_asm("timing T period=9 e1=5\nslot A timing=T next=A\nrow scope=A when=bitcnt goto=A do=lookup window=e1e2\n"))
_ROWTGT = ("timing L period=20\ntiming S period=%d\nslot I timing=L rep=forever\nslot A timing=S next=I\n"
           "row scope=I when=fifo goto=A%s\n")
fact("gpasm: a slot entered by a row in clock 1 of its scope slot needs 10 clocks on E0", "sec:minslot",
     _raises_asm(_ROWTGT % (9, "")) and not _raises_asm(_ROWTGT % (10, "")))
fact("gpasm: with a row window that opens after 5 clocks the target slot needs MINSLOT only", "sec:minslot",
     not _raises_asm(("timing L period=20 e2=5\ntiming S period=6\nslot I timing=L rep=forever\nslot A timing=S next=I\n"
                      "row scope=I when=fifo goto=A window=after2\n")))
REFKIND = {"tab": "Table", "fig": "Figure", "sec": "Section"}
rows = [r"%d & %s & %s~\ref{%s} & %s \\" % (i + 1, tex(d), REFKIND[r.split(":")[0]], r, "holds" if ok else r"\textbf{FAILS}") for i, (d, r, ok) in enumerate(FACTS)]
w("facts.tex", "\n".join(rows) + "\n")
bad = [d for d, r, ok in FACTS if not ok]
if bad:
    sys.stderr.write("gen.py: statements of the manual no longer hold: %s\n" % "; ".join(bad))
    sys.exit(1)

print("gen.py: OK")
