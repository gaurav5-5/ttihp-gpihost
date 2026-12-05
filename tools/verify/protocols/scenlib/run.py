"""run.py: play a scenario on the Python chip model (gpmodel.GPIHostOracle) or on the RTL harness (tb/tb_core_harness.v with
tb/core_harness.v around the chip blocks of rtl/), and hold what came out in one result type for the checks and the vector writer.

Sequence (both runs): reset with the pads at their idle levels; all host frames except the last; wait busy 0; the soft
reset of pack_bitstream; PRE_IDLE idle clocks; the run REG_WRITE 0x03; then nclk recorded clocks with the stimulus.
The model applies a frame in zero time (gpmodel.apply_host_frame); the RTL harness plays the same frames as the
byte / register writes the host link would make (one byte write every 4 clocks) through the real gp_cfg_bridge.
"""
import os
import subprocess
import time
from fractions import Fraction

from . import paths
from .scenario import Scenario, gpmodel

PRE_IDLE = 16


def pad_level(ext, out, oe, wired):
    """uio pad levels: wired-AND pads ext & (oe ? out : 1); others oe ? out : ext."""
    w = wired & 0xFF
    lvl_w = ext & ((~oe & 0xFF) | out)
    lvl_p = (oe & out) | (~oe & ext)
    return ((w & lvl_w) | (~w & lvl_p)) & 0xFF


class RunResult:
    """rows[k] = (uio_in, uio_out, uio_oe, uo_out): pad levels in cycle k and pad outputs after edge k."""

    def __init__(self, sc: Scenario, source, ext_uio, ext_ui, rows, fifo, status, ovf, seconds):
        self.sc = sc
        self.source = source
        self.ext_uio = ext_uio
        self.ext_ui = ext_ui
        self.rows = rows
        self.fifo = fifo                 # [(engine, word, clock)]
        self.status = status             # final 0xE50 word
        self.ovf = ovf                   # final REG 0x07
        self.seconds = seconds
        self.T = Fraction(sc.clk_ns)

    def fifo_words(self, e):
        return [w for (ee, w, _k) in self.fifo if ee == e]

    def level_list(self, pad):
        """Pad level per cycle k (what the outside world sees on the wire in cycle k)."""
        if pad.startswith("U"):
            q = int(pad[1:])
            out = [0]
            for r in self.rows[:-1]:
                out.append((r[3] >> q) & 1)
            return out
        p = int(pad[1:])
        if p < 8:
            return [(r[0] >> p) & 1 for r in self.rows]
        return [(x >> (p - 8)) & 1 for x in self.ext_ui]

    def bus(self, pad, t_offset=0):
        """Pad level as an event list [(t_ns, level)] (first entry at t = 0, then changes only); integer ns."""
        lv = self.level_list(pad)
        if not lv:
            return []
        ev = [(0, lv[0])]
        for k in range(1, len(lv)):
            if lv[k] != lv[k - 1]:
                ev.append((int(round(k * self.T)) + t_offset, lv[k]))
        return ev

    def t_end(self):
        return int(round(len(self.rows) * self.T))


def _model_drain(o, k, fifo):
    rsp = o.apply_host_frame(gpmodel.block_read_frame(0x3940, 4))
    st = rsp[0] | (rsp[1] << 8) | (rsp[2] << 16) | (rsp[3] << 24)
    mask = 0
    for e in range(3):
        if (st >> (8 * e + 3)) & 7:
            h = o.apply_host_frame(gpmodel.block_read_frame(0x3900 + 4 * e, 4))
            fifo.append((e, h[0] | (h[1] << 8) | (h[2] << 16) | (h[3] << 24), k))
            mask |= 1 << e
    if mask:
        r = o.apply_host_frame(gpmodel.reg_write_frame(0x05, mask))
        if r[-1] != gpmodel.RESP_OK:
            raise RuntimeError("model: pop answered %r" % (r,))


def run_model(sc: Scenario, frames=None, stim=None):
    t0 = time.time()
    if frames is None:
        frames = sc.frames()
    if stim is None:
        stim = sc.stimulus()
    ext_uio, ext_ui = stim
    o = gpmodel.GPIHostOracle(arch_path=paths.ARCH[sc.variant], fd=4, fast_pad=1)
    wired = sc.wired_mask()
    for f in frames[:-1]:
        r = o.apply_host_frame(f)
        if r[-1] != gpmodel.RESP_OK:
            raise RuntimeError("model: frame %s answered %r" % (f.hex(), r))
    for _ in range(PRE_IDLE):
        o.step(ui_in6=ext_ui[0], uio_in=pad_level(ext_uio[0], o.uio_out, o.uio_oe, wired))
    r = o.apply_host_frame(frames[-1])
    if r[-1] != gpmodel.RESP_OK:
        raise RuntimeError("model: run frame answered %r" % (r,))
    rows = []
    fifo = []
    drain = sc.drain
    for k in range(sc.nclk):
        lvl = pad_level(ext_uio[k], o.uio_out, o.uio_oe, wired)
        o.step(ui_in6=ext_ui[k], uio_in=lvl)
        rows.append((lvl, o.uio_out, o.uio_oe, o.uo_out6))
        if drain and (k % drain) == drain - 1:
            _model_drain(o, k, fifo)
    for _ in range(6):
        _model_drain(o, sc.nclk, fifo)
    rsp = o.apply_host_frame(gpmodel.block_read_frame(0x3940, 4))
    status = rsp[0] | (rsp[1] << 8) | (rsp[2] << 16) | (rsp[3] << 24)
    ovf = o.apply_host_frame(gpmodel.reg_read_frame(0x07))[0]
    return RunResult(sc, "model", ext_uio, ext_ui, rows, fifo, status, ovf, time.time() - t0)


# ---------------------------------------------------------------- RTL
def rtl_sources(variant):
    """Testbench files of this suite, the chip blocks from rtl/, and the SRAM macro models from the PDK."""
    r, t = paths.RTL, paths.TB
    sram = paths.sram_verilog_dir()
    return [os.path.join(t, "tb_core_harness.v"), os.path.join(t, "core_harness.v"),
            os.path.join(t, "sg13cmos5l_dlygate4sd3_1.v")] + [os.path.join(r, f) for f in (
        "gp_cfg_bridge.v", "gp_pinmat.v", "gp_stream_fifos.v", "gp_fifo.v", "gp_wdr_stage.v",
        "ce_core.v", "ce_slotsram.v", "ce_sramarb.v", "ce_eng_lat.v", "ce_slotlat.v", "ce_lutcell.v", "lfsr_unit.v",
        "runlen_unit.v", "match_row.v", "ce_wcfg.v", "ce_lgate.v", "ce_lword.v", "ce_wreg.v", "bx_cell.v",
        "bx_wreg.v", "bx_block.v")] + [os.path.join(sram, "RM_IHPSG13_1P_256x32_c2_bm_bist.v"),
                                       os.path.join(sram, "RM_IHPSG13_1P_core_behavioral_bm_bist.v")]


def rtl_compile(variant):
    """Compile once per run into out/sim. rtl/ holds one bx_block, the K=16 fabric, so only variant K16 has an RTL run."""
    if variant != "K16":
        raise RuntimeError("no RTL for bx_block variant %s: rtl/bx_block.v is the K=16 fabric" % variant)
    os.makedirs(paths.SIMWORK, exist_ok=True)
    out = os.path.join(paths.SIMWORK, "core_harness_%s.vvp" % variant)
    srcs = rtl_sources(variant)
    if os.path.exists(out) and all(os.path.getmtime(s) <= os.path.getmtime(out) for s in srcs):
        return out
    cmd = ["iverilog", "-g2012", "-D", "SIM", "-D", "FUNCTIONAL", "-o", out] + srcs
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        raise RuntimeError("iverilog failed:\n" + p.stdout + p.stderr)
    return out


def frames_to_ops(frames):
    ops = []
    for f in frames[:-1]:
        if f[0] == gpmodel.OP_LOAD:
            addr = f[1] | (f[2] << 8)
            ln = f[3] | (f[4] << 8)
            for k, b in enumerate(f[5:5 + ln]):
                ops.append("W %04x %02x" % ((addr + k) & 0xFFFF, b))
        elif f[0] == gpmodel.OP_WRITE:
            if f[1] >= 2:
                if f[1] == 0x04:
                    ops.append("B")
                ops.append("R %02x %02x" % (f[1], f[2]))
                if f[1] == 0x04:
                    ops.append("B")
        else:
            raise ValueError("unexpected frame before run: %s" % f.hex())
    ops.append("B")
    ops.append("I %d" % PRE_IDLE)
    last = frames[-1]
    ops.append("R %02x %02x" % (last[1], last[2]))
    ops.append("G")
    return ops


def run_rtl(sc: Scenario, frames=None, stim=None, tag=None):
    t0 = time.time()
    if frames is None:
        frames = sc.frames()
    if stim is None:
        stim = sc.stimulus()
    ext_uio, ext_ui = stim
    vvp = rtl_compile(sc.variant)
    wd = os.path.join(paths.SIMWORK, tag or sc.name)
    os.makedirs(wd, exist_ok=True)
    f_ops, f_stim = os.path.join(wd, "ops.txt"), os.path.join(wd, "stim.txt")
    f_out, f_fifo, f_log = os.path.join(wd, "out.txt"), os.path.join(wd, "fifo.txt"), os.path.join(wd, "sim.log")
    with open(f_ops, "w") as fh:
        fh.write("\n".join(frames_to_ops(frames)) + "\n")
    with open(f_stim, "w") as fh:
        fh.write("".join("%02x %02x\n" % (a, b) for a, b in zip(ext_uio, ext_ui)))
    half_ps = int(round(Fraction(sc.clk_ns) * 500))
    cmd = ["vvp", "-n", vvp, "+OPS=" + f_ops, "+STIM=" + f_stim, "+OUT=" + f_out, "+FIFO=" + f_fifo,
           "+NCLK=%d" % sc.nclk, "+WIRED=%02x" % sc.wired_mask(), "+DRAIN=%d" % sc.drain, "+HALF=%d" % half_ps]
    with open(f_log, "w") as lg:
        p = subprocess.run(cmd, stdout=lg, stderr=subprocess.STDOUT, cwd=wd)
    log = open(f_log).read()
    if p.returncode != 0 or "RESULT: PASS" not in log:
        raise RuntimeError("RTL run failed (%s): %s" % (f_log, log[-2000:]))
    rows = []
    with open(f_out) as fh:
        for line in fh:
            a = line.split()
            rows.append(tuple(int(x, 16) for x in a))
    fifo = []
    status, ovf = 0, 0
    with open(f_fifo) as fh:
        for line in fh:
            a = line.split()
            if a[0] == "S":
                status, ovf = int(a[1], 16), int(a[2], 16)
            else:
                fifo.append((int(a[0]), int(a[1], 16), int(a[2])))
    return RunResult(sc, "rtl", ext_uio, ext_ui, rows, fifo, status, ovf, time.time() - t0)


def compare(a: RunResult, b: RunResult, limit=8):
    """Clock-by-clock comparison of two runs. Returns (n_mismatching_clocks, [first mismatches], fifo_equal)."""
    names = ("uio_in", "uio_out", "uio_oe", "uo_out")
    bad = []
    n = 0
    for k, (ra, rb) in enumerate(zip(a.rows, b.rows)):
        if ra != rb:
            n += 1
            if len(bad) < limit:
                diffs = ["%s %s=%02x %s=%02x" % (nm, a.source, x, b.source, y)
                         for nm, x, y in zip(names, ra, rb) if x != y]
                bad.append("clock %d: %s" % (k, ", ".join(diffs)))
    if len(a.rows) != len(b.rows):
        n += abs(len(a.rows) - len(b.rows))
        bad.append("row counts differ: %d vs %d" % (len(a.rows), len(b.rows)))
    fa = [(e, w) for (e, w, _k) in a.fifo]
    fb = [(e, w) for (e, w, _k) in b.fifo]
    return n, bad, fa == fb
