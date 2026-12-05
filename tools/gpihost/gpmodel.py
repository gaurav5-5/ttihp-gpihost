#!/usr/bin/env python3
"""gpmodel.py: Full-image bitstream packer, host frame builder, and cycle-accurate GPIHost reference oracle.

Implements the configuration words, frames and these 8 host rules:
  1. Read status (REG_READ 0x05 or BLOCK_READ 0xE50) before BLOCK_READ 0xE40..0xE42 + REG_WRITE 0x05 rx_pop.
  2. REG_WRITE to 0x02..0xFF carries 4th byte chk = ~(addr ^ data) & 0xFF; mismatch returns 0x3C and writes nothing.
  3. Send run_ctrl (0x03), soft_rst (0x04), and rx_pop (0x05) via checked REG_WRITE, never BLOCK_LOAD 0xE21/0xE22.
  4. Sequenced soft_rst on a running block: blk_run low, soft_rst on clock 2, held >= 4 clocks and until busy == 0.
  5. After stopping an SRAM engine, wait for busy == 0 before restarting.
  6. Send one soft_rst (REG_WRITE 0x04) after programming and before first run so lfsr_unit loads c_init & kmask.
  7. Whole 32-bit word writes only; writes to a running block are dropped while still answering 0xA5.
  8. Byte-aligned 0xE50 status layout: byte e (0..2) = {rx_ovf, tx_ovf, rx_cnt[2:0], tx_cnt[2:0]}, byte 3 = {run_ctrl, busy_rb}.
"""
import json
import os
import struct
from collections import deque
from . import bxmap

OP_WRITE = 0x01
OP_READ = 0x02
OP_LOAD = 0x10
OP_BREAD = 0x11

RESP_OK = 0xA5
RESP_CRC = 0x3C
RESP_BAD = 0xF0

DEFAULT_ARCH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "arch", "N16_K16.json")


def crc16_ccitt_false(data, init=0xFFFF):
    crc = init & 0xFFFF
    for b in data:
        crc ^= (b & 0xFF) << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if (crc & 0x8000) else ((crc << 1) & 0xFFFF)
    return crc


def reg_write_frame(addr, data):
    """Build REG_WRITE frame: 3 bytes for 0x00..0x01, 4 bytes with chk = ~(addr^data) for >= 0x02."""
    a = addr & 0xFF
    d = data & 0xFF
    if a <= 0x01:
        return bytes([OP_WRITE, a, d])
    chk = (~(a ^ d)) & 0xFF
    return bytes([OP_WRITE, a, d, chk])


def reg_read_frame(addr):
    return bytes([OP_READ, addr & 0xFF])


def block_load_frame(byte_addr, payload):
    payload = bytes(payload)
    if not 0 <= byte_addr <= 0xFFFF or len(payload) > 0xFFFF:
        raise ValueError("byte_addr or payload length out of 16-bit range")
    hdr = bytes([OP_LOAD, byte_addr & 0xFF, byte_addr >> 8, len(payload) & 0xFF, len(payload) >> 8])
    body = hdr + payload
    crc = crc16_ccitt_false(body)
    return body + bytes([crc >> 8, crc & 0xFF])


def block_read_frame(byte_addr, byte_len):
    if not 0 <= byte_addr <= 0xFFFF or not 0 <= byte_len <= 0xFFFF:
        raise ValueError("byte_addr or byte_len out of 16-bit range")
    hdr = bytes([OP_BREAD, byte_addr & 0xFF, byte_addr >> 8, byte_len & 0xFF, byte_len >> 8])
    crc = crc16_ccitt_false(hdr)
    return hdr + bytes([crc >> 8, crc & 0xFF])


def gen_trace(frame, n=4, t0=0):
    """Generate [(t, frm, din)] pin events for a host frame at bit divider `n` clocks/bit."""
    if n < 1:
        raise ValueError("divider must be >= 1")
    bits = []
    for byte in frame:
        for i in range(8):
            bits.append((byte >> i) & 1)
    ev = [(t0, 0, 0)]
    frm, din = 0, 0
    t = t0 + n
    for b in bits:
        if b != din:
            ev.append((t, frm, b))
            din = b
        t += n
    ev.append((t, 1, din))
    ev.append((t + 1, 1, 0))
    return ev, t


def decode_e50_status(word32):
    """Decode byte-aligned 0xE50 status word."""
    w = word32 & 0xFFFFFFFF
    engs = []
    for e in range(3):
        b = (w >> (8 * e)) & 0xFF
        engs.append({
            "tx_cnt": b & 0x7,
            "rx_cnt": (b >> 3) & 0x7,
            "tx_ovf": (b >> 6) & 0x1,
            "rx_ovf": (b >> 7) & 0x1,
        })
    b3 = (w >> 24) & 0xFF
    return {
        "busy": b3 & 0xF,
        "run_ctrl": (b3 >> 4) & 0xF,
        "engines": engs,
    }


def _contiguous_word_runs(word_map):
    """Group sorted {word_addr: uint32} into contiguous [(start_word_addr, bytes_le), ...] runs."""
    if not word_map:
        return []
    addrs = sorted(word_map)
    runs = []
    cur_start = addrs[0]
    cur_buf = bytearray(struct.pack("<I", word_map[addrs[0]] & 0xFFFFFFFF))
    prev = addrs[0]
    for a in addrs[1:]:
        if a == prev + 1:
            cur_buf.extend(struct.pack("<I", word_map[a] & 0xFFFFFFFF))
        else:
            runs.append((cur_start, bytes(cur_buf)))
            cur_start = a
            cur_buf = bytearray(struct.pack("<I", word_map[a] & 0xFFFFFFFF))
        prev = a
    runs.append((cur_start, bytes(cur_buf)))
    return runs


def _complete_pinmat_map(pinmat):
    """Return full zero-padded gp_pinmat word map (offsets 0x00..0x02 and 0x10..0x1D)."""
    pm = {0x00: 0, 0x01: 0, 0x02: 0}
    for i in range(14):
        pm[0x10 + i] = 0
    if pinmat:
        for k, v in pinmat.items():
            off = k - 0xE00 if k >= 0xE00 else k
            pm[off] = v & 0xFFFFFFFF
    return pm


def pack_bitstream(
    e0=None,
    e1=None,
    e2=None,
    bx=None,
    pinmat=None,
    filt_bypass=0x3FFF,
    pipe_cfg=0,
    tx_init=None,
    run_mask=None,
):
    """Pack complete zero-padded block images into host frames obeying all GPIHost host rules.

    Returns list[bytes] of host frames in exact execution order:
      1. Raw A6 SRAM table loads (0x300..0x3FF) first so subsequent slot/row writes trigger the final scan
      2. Complete zero-padded block loads for E0 (0x000), E1 (0x400), E2 (0x800), bx_block (0xC00), gp_pinmat (0xE00)
      3. System config 0xE20 (filt_bypass) and, if pipe_cfg != 0, 0xE21 (pipe_cfg + fifo_flush)
      4. Initial TX FIFO words (0xE30..0xE32)
      5. Checked REG_WRITE(0x04, active_mask) — mandatory pre-run soft_rst (Host Rule 6)
      6. Checked REG_WRITE(0x03, run_mask) — start engines/LUT fabric (Host Rule 3; never via BLOCK_LOAD 0xE22)
    """
    frames = []
    active = 0
    blocks = [(0, 0x000, e0), (1, 0x400, e1), (2, 0x800, e2)]
    # 1. Raw A6 lookup words first (offsets 0x300..0x3FF)
    for idx, base_w, wmap in blocks:
        if wmap is not None:
            active |= 1 << idx
            raw_map = {base_w + a: v for a, v in wmap.items() if 0x300 <= a <= 0x3FF}
            for sw, payload in _contiguous_word_runs(raw_map):
                frames.append(block_load_frame(sw * 4, payload))
    # 2. Engine tables/registers (offsets 0x000..0x2FF, never 0x24C)
    for idx, base_w, wmap in blocks:
        if wmap is not None:
            core_map = {base_w + a: v for a, v in wmap.items() if 0 <= a < 0x300 and a != 0x24C}
            for sw, payload in _contiguous_word_runs(core_map):
                frames.append(block_load_frame(sw * 4, payload))
    # 3. bx_block (0xC00)
    if bx is not None:
        active |= 1 << 3
        bx_global = {(0xC00 + (a - 0xC00 if a >= 0xC00 else a)): v for a, v in bx.items()}
        for sw, payload in _contiguous_word_runs(bx_global):
            frames.append(block_load_frame(sw * 4, payload))
    # 4. gp_pinmat (0xE00..0xE02, 0xE10..0xE1D — always complete zero-padded)
    pm_map = {0xE00 + off: v for off, v in _complete_pinmat_map(pinmat).items()}
    for sw, payload in _contiguous_word_runs(pm_map):
        frames.append(block_load_frame(sw * 4, payload))
    # 5. 0xE20 (filt_bypass) and optional 0xE21 (pipe_cfg + flush)
    sys_words = {0xE20: filt_bypass & 0x3FFF}
    if pipe_cfg:
        sys_words[0xE21] = ((pipe_cfg & 0x3F) << 16) | (0x7 << 8)
    for sw, payload in _contiguous_word_runs(sys_words):
        frames.append(block_load_frame(sw * 4, payload))
    # 6. Initial TX FIFO pushes (0xE30..0xE32)
    if tx_init:
        for e, words in sorted(tx_init.items()):
            for w in words:
                frames.append(block_load_frame((0xE30 + e) * 4, struct.pack("<I", w & 0xFFFFFFFF)))
    # 7. Host Rule 6: mandatory soft_rst before first run
    target_run = active if run_mask is None else (run_mask & 0xF)
    srst_mask = active | target_run
    if srst_mask:
        frames.append(reg_write_frame(0x04, srst_mask))
    # 8. Host Rule 3: start via checked REG_WRITE 0x03
    if target_run or run_mask is not None:
        frames.append(reg_write_frame(0x03, target_run))
    return frames


class _EngineSim:
    """Cycle-accurate behavioral model of ce_core (+ local/SRAM slot backing)."""

    def __init__(self, eid, sa, sram=None):
        self.eid = eid
        self.sa = sa
        self.sram = sram  # shared list[256] of uint32 for E0/E1; None for E2
        self.slot_lo = [0] * (1 << sa)
        self.slot_hi = [0] * (1 << sa)
        self.chars = [0] * 24
        self.tsets = [0] * 8
        self.rows = [0] * 16
        self.cells = [0] * 6
        self.regs = {a: 0 for a in list(range(0x240, 0x24C)) + [0x24D]}
        self.reset_runtime(hard=True)

    def reset_runtime(self, hard=False):
        self.slot = 0
        self.started = 0
        self.pcnt = 0
        self.xcnt = 0
        self.sl = 0
        self.rep = 0
        self.rep_rx = 0
        self.p1 = 0
        self.p2 = 0
        self.pout = 0
        self.poe = 0
        self.rx_sr = 0
        self.tx_sr = 0
        self.bcnt = 0
        self.nrzi_prev = 0
        self.flag0 = 0
        self.fail_q = 0
        self.rl_state = 0
        self.rl_count = 0
        self.rl_last = 0
        if hard:
            self.sp = 0
            self.lfsr = 0
        else:
            w = self.regs[0x249] & 0x3F
            kmask = 0 if w == 0 else ((1 << min(w, 32)) - 1)
            self.lfsr = (self.regs[0x247] & 0xFFFF) & kmask

    def write_cfg(self, addr, word):
        nslots = 1 << self.sa
        if 0 <= addr < nslots:
            self.slot_lo[addr] = word & 0xFFFFFFFF
            if self.sram is not None:
                self.sram[(self.eid << 6) | addr] = word & 0xFFFFFFFF
        elif 0x100 <= addr < 0x100 + nslots:
            idx = addr - 0x100
            val = word & (nslots - 1)
            self.slot_hi[idx] = val
            if self.sram is not None:
                sw = 0xC0 | (self.eid << 4) | (idx >> 2)
                sh = (idx & 3) * 6
                self.sram[sw] = (self.sram[sw] & ~(0x3F << sh)) | ((val & 0x3F) << sh)
        elif 0x200 <= addr < 0x218:
            self.chars[addr - 0x200] = word & 0xFFF
        elif 0x220 <= addr < 0x228:
            self.tsets[addr - 0x220] = word & 0x03FFFFFF
        elif 0x230 <= addr < 0x240:
            self.rows[addr - 0x230] = word & 0xFFFFFFFF
        elif addr in self.regs:
            self.regs[addr] = word & 0xFFFFFFFF
        elif 0x250 <= addr < 0x256:
            self.cells[addr - 0x250] = word & 0xFFFFFFFF
        elif self.sram is not None and 0x300 <= addr <= 0x3FF:
            self.sram[addr - 0x300] = word & 0xFFFFFFFF

    def _lfsr_residue_eq(self):
        w = self.regs[0x249] & 0x3F
        kmask = (1 << min(w, 32)) - 1 if w > 0 else 0
        return int(((self.lfsr ^ (self.regs[0x248] & 0xFFFF)) & kmask) == 0)

    def eval_comb(self, s4, c_run, soft_rst, fifo_ready, peer_in):
        c_pre = self.regs[0x240] & 0xFFF
        c_msb = (self.regs[0x240] >> 12) & 1
        c_thr = self.regs[0x241] & 0x3F
        c_rxsrc = (self.regs[0x24B] >> 1) & 1
        c_nrzi = self.regs[0x24B] & 1
        c_rl4 = self.regs[0x24A] & 0xF
        c_ones = (self.regs[0x24A] >> 4) & 1

        lo = self.slot_lo[self.slot]
        nxt_default = self.slot_hi[self.slot]
        w_ch = [(lo >> (5 * i)) & 0x1F for i in range(4)]
        w_tset = (lo >> 20) & 0x7
        w_start = (lo >> 23) & 0x7
        w_rep = (lo >> 26) & 0x1F
        w_rmode = (lo >> 31) & 1

        ts = self.tsets[w_tset]
        t_per = ts & 0x3F
        t_e1 = (ts >> 6) & 0x3F
        t_e2 = (ts >> 12) & 0x3F
        t_e3 = (ts >> 18) & 0x3F
        t_ps = (ts >> 24) & 0x3
        xm = (0, 3, 15, 63)[t_ps]

        rise = s4 & (~self.sp & 0xF)
        fall = (~s4 & 0xF) & self.sp
        match1 = int(((self.rx_sr ^ self.regs[0x242]) & self.regs[0x243]) == 0)
        match2 = int(((self.rx_sr ^ self.regs[0x244]) & self.regs[0x245]) == 0)

        bus = s4 | (rise << 4) | (fall << 8) | (match1 << 12) | (self.fail_q << 13) | (peer_in << 14)
        cellout = 0
        for ci in range(6):
            cw = self.cells[ci]
            idx = 0
            for p in range(4):
                sel = (cw >> (16 + 4 * p)) & 0xF
                idx |= ((bus >> sel) & 1) << p
            if (cw >> idx) & 1:
                cellout |= 1 << ci

        # Start & timing
        ln_no_rdone = [
            0,
            int(self.bcnt == c_thr),
            int(bool(fifo_ready)),
            match1,
            (cellout >> 0) & 1,
            (cellout >> 1) & 1,
            (cellout >> 2) & 1,
            (cellout >> 3) & 1,
            (cellout >> 4) & 1,
            (cellout >> 5) & 1,
            self._lfsr_residue_eq(),
            0,
            match2,
            self.flag0,
            self.fail_q,
            int(bool(peer_in)),
        ]
        start_ok = 1 if w_start == 0 else ln_no_rdone[w_start]
        go = int(bool(c_run) and (self.started or start_ok))
        ptick = int(self.pcnt == c_pre)
        stick = int(ptick and ((self.xcnt & xm) == xm))
        first = int(go and self.pcnt == 0 and ((self.xcnt & xm) == 0))
        ev0 = int(first and self.sl == 0)
        ev1 = int(first and self.sl == t_e1)
        ev2 = int(first and self.sl == t_e2)
        ev3 = int(first and self.sl == t_e3)

        rep_eff = self.rep if self.started else ((self.rx_sr & 0x1F) if self.rep_rx else w_rep)
        rep_last = int((not w_rmode) and (rep_eff == 0))
        slot_end = int(go and stick and (self.sl == t_per))
        rdone = int(slot_end and rep_last)

        # Waveform actions
        acts = []
        for i in range(4):
            ch = self.chars[w_ch[i]] if w_ch[i] < 24 else 0
            if ev3:
                a = (ch >> 9) & 7
            elif ev2:
                a = (ch >> 6) & 7
            elif ev1:
                a = (ch >> 3) & 7
            elif ev0:
                a = ch & 7
            else:
                a = 0
            acts.append(a)

        smp_any = int(any(a == 6 for a in acts))
        smp_bit = 0
        for i in range(4):
            if acts[i] == 6:
                smp_bit = (s4 >> i) & 1
                break
        bit_x = (1 - (smp_bit ^ self.nrzi_prev)) if c_nrzi else smp_bit
        rem_full = int(c_rl4 != 0 and self.rl_count >= c_rl4)
        stuff_remove = int(smp_any and rem_full and (bit_x != self.rl_last))
        err_flag = int(smp_any and rem_full and (bit_x == self.rl_last))

        ln = list(ln_no_rdone)
        ln[0] = rdone
        ln[11] = err_flag

        # Reaction rows (lowest index wins)
        sa = self.sa
        rhit, rtgt, ract = 0, 0, 0
        for r in range(16):
            rw = self.rows[r]
            en = (rw >> (2 * sa + 9)) & 1
            if not (c_run and en):
                continue
            anyb = (rw >> (sa + 5)) & 1
            scp = (rw >> (sa + 6)) & ((1 << sa) - 1)
            if not (anyb or scp == self.slot):
                continue
            cond = (rw >> (sa + 1)) & 0xF
            pol = (rw >> sa) & 1
            if ln[cond] != pol:
                continue
            win = (rw >> (2 * sa + 10)) & 0x3
            rwok = (1, int(not self.p1), int(self.p1 and not self.p2), int(bool(self.p2)))[win]
            if not rwok:
                continue
            rhit = 1
            rtgt = rw & ((1 << sa) - 1)
            ract = (rw >> (2 * sa + 6)) & 0x7
            if self.sram is not None and ((rw >> (2 * sa + 12)) & 1):
                ract |= 8
            break

        rx_newest = (self.rx_sr & 1) if c_msb else ((self.rx_sr >> 31) & 1)
        tx_bit = ((self.tx_sr >> 31) & 1) if c_msb else (self.tx_sr & 1)
        dbit = rx_newest if c_rxsrc else tx_bit

        pout_d, poe_d = 0, 0
        for i, a in enumerate(acts):
            cur_o = (self.pout >> i) & 1
            cur_oe = (self.poe >> i) & 1
            if a == 1:
                no, noe = 0, 1
            elif a == 2:
                no, noe = 1, 1
            elif a == 3:
                no, noe = dbit, 1
            elif a == 4:
                no, noe = 1 - dbit, 1
            elif a == 5:
                no, noe = cur_o, 0
            else:
                no, noe = cur_o, cur_oe
            pout_d |= no << i
            poe_d |= noe << i
        if soft_rst:
            pout_d, poe_d = 0, 0

        cmp_bad = int(any(acts[i] == 7 and (((s4 >> i) & 1) != dbit) for i in range(4)))
        tx_adv = int(any(a in (3, 4) for a in acts))
        etrans = int((not rhit) and slot_end and rep_last)
        erep = int((not rhit) and slot_end and (not rep_last))

        return {
            "pout_d": pout_d,
            "poe_d": poe_d,
            "rhit": rhit,
            "rtgt": rtgt,
            "ract": ract,
            "etrans": etrans,
            "erep": erep,
            "go": go,
            "ptick": ptick,
            "stick": stick,
            "ev1": ev1,
            "ev2": ev2,
            "rep_eff": rep_eff,
            "nxt_default": nxt_default,
            "smp_any": smp_any,
            "smp_bit": smp_bit,
            "bit_x": bit_x,
            "stuff_remove": stuff_remove,
            "err_flag": err_flag,
            "cmp_bad": cmp_bad,
            "tx_adv": tx_adv,
            "match2": match2,
            "c_msb": c_msb,
            "c_ones": c_ones,
        }

    def commit_edge(self, s4, c_run, soft_rst, tx_word, comb):
        self.sp = s4 & 0xF
        if soft_rst:
            self.reset_runtime(hard=False)
            return
        self.pout = comb["pout_d"]
        self.poe = comb["poe_d"]

        sch = comb["rhit"] or comb["etrans"]
        if not c_run:
            self.slot = 0
            self.started = 0
            self.pcnt = 0
            self.xcnt = 0
            self.sl = 0
            self.rep_rx = 0
            self.p1 = 0
            self.p2 = 0
        else:
            if comb["rhit"]:
                self.slot = comb["rtgt"]
            elif comb["etrans"]:
                self.slot = comb["nxt_default"]
            if sch:
                self.started = 0
            elif comb["go"]:
                self.started = 1
            if sch or comb["erep"]:
                self.pcnt = 0
                self.xcnt = 0
                self.sl = 0
                self.p1 = 0
                self.p2 = 0
            elif comb["go"]:
                if comb["ptick"]:
                    self.pcnt = 0
                    self.xcnt = (self.xcnt + 1) & 0x3F
                else:
                    self.pcnt = (self.pcnt + 1) & 0xFFF
                if comb["stick"]:
                    self.sl = (self.sl + 1) & 0x3F
                if comb["ev1"]:
                    self.p1 = 1
                if comb["ev2"]:
                    self.p2 = 1
            if comb["go"]:
                self.rep = (comb["rep_eff"] - 1) & 0x1F if comb["erep"] else comb["rep_eff"]
            if comb["rhit"] and comb["ract"] == 4:
                self.rep_rx = 1
            elif comb["go"] and not self.started:
                self.rep_rx = 0

        act_pull = int(bool(comb["rhit"] and comb["ract"] == 2))
        act_clr = int(bool(comb["rhit"] and comb["ract"] == 3))
        act_raise = int(bool(comb["rhit"] and comb["ract"] == 5))
        act_lower = int(bool(comb["rhit"] and comb["ract"] == 6))
        act_seed = int(bool(comb["rhit"] and comb["ract"] == 7))
        act_tlu = int(bool(comb["rhit"] and comb["ract"] == 8 and self.sram is not None))

        if act_raise:
            self.flag0 = 1
        elif act_lower:
            self.flag0 = 0
        if sch or comb["erep"]:
            self.fail_q = 0
        elif comb["cmp_bad"]:
            self.fail_q = 1

        rx_shift = int(bool(comb["smp_any"] and not comb["stuff_remove"]))
        if rx_shift:
            if comb["c_msb"]:
                self.rx_sr = ((self.rx_sr << 1) | comb["bit_x"]) & 0xFFFFFFFF
            else:
                self.rx_sr = ((comb["bit_x"] << 31) | (self.rx_sr >> 1)) & 0xFFFFFFFF

        if act_pull:
            self.tx_sr = tx_word & 0xFFFFFFFF
        elif act_tlu:
            tlu_rx = (self.rx_sr & 0xFF) if comb["c_msb"] else ((self.rx_sr >> 24) & 0xFF)
            base = self.regs[0x24D] & 0x3
            mword = self.sram[(base << 6) | (tlu_rx >> 2)]
            byte = (mword >> (8 * (tlu_rx & 3))) & 0xFF
            self.tx_sr = (byte << 24) if comb["c_msb"] else byte
        elif comb["tx_adv"]:
            if comb["c_msb"]:
                self.tx_sr = (self.tx_sr << 1) & 0xFFFFFFFF
            else:
                self.tx_sr = (self.tx_sr >> 1) & 0xFFFFFFFF

        if act_clr:
            self.bcnt = 0
            self.nrzi_prev = 0
        else:
            if rx_shift:
                self.bcnt = (self.bcnt + 1) & 0x3F
            if comb["smp_any"]:
                self.nrzi_prev = comb["smp_bit"]

        # runlen_unit remove mode
        if comb["smp_any"]:
            if comb["stuff_remove"]:
                self.rl_last = comb["bit_x"]
                self.rl_count = 0 if comb["c_ones"] else 1
            elif comb["err_flag"]:
                self.rl_count = min(15, self.rl_count + 1)
            else:
                if comb["c_ones"]:
                    self.rl_count = min(15, self.rl_count + 1) if comb["bit_x"] else 0
                else:
                    same = self.rl_count != 0 and (comb["bit_x"] == self.rl_last)
                    self.rl_count = min(15, self.rl_count + 1) if same else 1
                self.rl_last = comb["bit_x"]

        # lfsr_unit
        w = self.regs[0x249] & 0x3F
        lmsb = (self.regs[0x249] >> 6) & 1
        kmask = (1 << min(w, 32)) - 1 if w > 0 else 0
        if act_clr or act_seed:
            self.lfsr = (self.regs[0x247] & 0xFFFF) & kmask
        elif rx_shift and w != 0:
            poly = (self.regs[0x246] & 0xFFFF) & kmask
            if lmsb:
                fb = ((self.lfsr >> (w - 1)) & 1) ^ comb["bit_x"]
                nxt = (self.lfsr << 1) & kmask
                self.lfsr = (nxt ^ poly) if fb else nxt
            else:
                fb = (self.lfsr & 1) ^ comb["bit_x"]
                nxt = self.lfsr >> 1
                self.lfsr = (nxt ^ poly) if fb else nxt


class GPIHostOracle:
    """Cycle-accurate Python reference oracle of GPIHost (shell + 2+1 engines + bx_block + FIFOs + pinmat)."""

    def __init__(self, arch_path=DEFAULT_ARCH, fd=4, fast_pad=1):
        with open(arch_path) as fh:
            self.arch = json.load(fh)
        self.fd = fd
        self.fast_pad = fast_pad
        self.sram = [0] * 256
        self.engines = [
            _EngineSim(0, 6, self.sram),
            _EngineSim(1, 6, self.sram),
            _EngineSim(2, 5, None),
        ]
        self.bx = bxmap.BxSimModel(self.arch)
        # Host link + bridge state
        self.div_reg = 4
        self.irq_mask = 0
        self.last_ok = 0
        self.crc_err = 0
        self.run_ctrl = 0
        self.cfg_filt_bypass = 0x3FFF
        self.pipe_cfg = 0
        # Pin matrix state
        self.in_sel = [0, 0, 0]
        self.uio_cfg = [0] * 8  # {cfg_od, out_sel[4:0]}
        self.oe_mode = [0] * 8
        self.uo_sel = [0] * 6
        self.uo_en = [0] * 6
        self.s1 = 0
        self.s2 = 0
        self.h0 = 0
        self.h1 = 0
        self.filt = 0
        self.uio_out = 0
        self.uio_oe = 0
        self.uo_out6 = 0
        # Top-level 1-FF registered engine pulses for bx_block
        self.match2_q = [0, 0, 0]
        self.tx_pull_q = [0, 0, 0]
        self.rx_push_q = [0, 0, 0]
        # Stream FIFOs
        self.tx_fifos = [deque() for _ in range(3)]
        self.rx_fifos = [deque() for _ in range(3)]
        self.tx_ovf = [0, 0, 0]
        self.rx_ovf = [0, 0, 0]

    def _pi(self):
        return (self.cfg_filt_bypass & self.s2) | ((~self.cfg_filt_bypass & 0x3FFF) & self.filt)

    def _write_word(self, wa, word):
        word &= 0xFFFFFFFF
        if wa < 0xC00:
            e = (wa >> 10) & 3
            off = wa & 0x3FF
            if off == 0x24C:
                if word & 1:
                    self.run_ctrl |= 1 << e
                else:
                    self.run_ctrl &= ~(1 << e)
            elif not ((self.run_ctrl >> e) & 1):
                self.engines[e].write_cfg(off, word)
        elif 0xC00 <= wa < 0xE00:
            if not ((self.run_ctrl >> 3) & 1):
                self.bx.write(wa & 0x3FF, word)
        elif 0xE00 <= wa < 0xE20:
            off = wa & 0x1F
            if off < 3:
                self.in_sel[off] = word & 0xFFFFF
            elif 0x10 <= off < 0x18:
                i = off - 0x10
                self.uio_cfg[i] = (((word >> 7) & 1) << 5) | (word & 0x1F)
                self.oe_mode[i] = (word >> 5) & 3
            elif 0x18 <= off < 0x1E:
                i = off - 0x18
                self.uo_sel[i] = word & 0x1F
                self.uo_en[i] = (word >> 6) & 1
        elif wa == 0xE20:
            self.cfg_filt_bypass = word & 0x3FFF
        elif wa == 0xE21:
            self.pipe_cfg = (word >> 16) & 0x3F
            self._apply_flush((word >> 8) & 7)
            self._apply_rx_pop((word >> 12) & 7)
            self._apply_soft_rst(word & 0xF)
        elif wa == 0xE22:
            self.run_ctrl = word & 0xF
        elif 0xE30 <= wa <= 0xE32:
            d = wa - 0xE30
            if ((self.pipe_cfg >> (2 * d)) & 3) != 0:
                self.tx_ovf[d] = 1
            elif len(self.tx_fifos[d]) < self.fd:
                self.tx_fifos[d].append(word)
            else:
                self.tx_ovf[d] = 1

    def _apply_flush(self, mask):
        for e in range(3):
            if (mask >> e) & 1:
                self.tx_fifos[e].clear()
                self.rx_fifos[e].clear()
                self.tx_ovf[e] = 0
                self.rx_ovf[e] = 0

    def _apply_rx_pop(self, mask):
        for e in range(3):
            if ((mask >> e) & 1) and self.rx_fifos[e]:
                self.rx_fifos[e].popleft()

    def _apply_soft_rst(self, mask):
        for e in range(3):
            if (mask >> e) & 1:
                self.engines[e].reset_runtime(hard=False)
        if (mask >> 3) & 1:
            self.bx.q = [0] * self.bx.N
            self.bx.prev = [0] * self.arch["nedge"]

    def _read_word(self, wa):
        if 0xE40 <= wa <= 0xE42:
            e = wa - 0xE40
            return self.rx_fifos[e][0] if self.rx_fifos[e] else 0
        if wa == 0xE50:
            w = ((self.run_ctrl & 0xF) << 28)
            for e in range(3):
                b = (
                    (self.rx_ovf[e] << 7)
                    | (self.tx_ovf[e] << 6)
                    | ((len(self.rx_fifos[e]) & 7) << 3)
                    | (len(self.tx_fifos[e]) & 7)
                )
                w |= b << (8 * e)
            return w
        if wa == 0xE51:
            bo = self.bx.bo_val((self.run_ctrl >> 3) & 1)
            return ((self._pi() & 0x3FFF) << 16) | bo
        if 0xE52 <= wa <= 0xE54:
            eng = self.engines[wa - 0xE52]
            return (eng.fail_q << 17) | (eng.flag0 << 16) | (eng.lfsr & 0xFFFF)
        if 0xE55 <= wa <= 0xE57:
            return self.engines[wa - 0xE55].rx_sr & 0xFFFFFFFF
        return 0

    def apply_host_frame(self, frame):
        """Apply a complete host frame transactionally and return the chip's response byte(s)."""
        frame = bytes(frame)
        if not frame:
            return bytes([RESP_BAD])
        op = frame[0]
        if op == OP_WRITE:
            if len(frame) < 3:
                return bytes([RESP_BAD])
            addr, data = frame[1], frame[2]
            if addr <= 0x01:
                if addr == 0x00:
                    self.div_reg = max(1, data)
                self.last_ok, self.crc_err = 1, 0
                return bytes([RESP_OK])
            if len(frame) < 4:
                self.crc_err, self.last_ok = 1, 0
                return bytes([RESP_CRC])
            chk = frame[3]
            if chk != ((~(addr ^ data)) & 0xFF):
                self.crc_err, self.last_ok = 1, 0
                return bytes([RESP_CRC])
            if addr == 0x02:
                self.irq_mask = data
            elif addr == 0x03:
                self.run_ctrl = data & 0xF
            elif addr == 0x04:
                self._apply_soft_rst(data & 0xF)
            elif addr == 0x05:
                self._apply_rx_pop(data & 0x7)
            self.last_ok, self.crc_err = 1, 0
            return bytes([RESP_OK])

        if op == OP_READ:
            addr = frame[1]
            if addr == 0x00:
                v = self.div_reg
            elif addr == 0x01:
                v = (self.crc_err << 1) | self.last_ok
            elif addr == 0x02:
                v = self.irq_mask
            elif addr == 0x03:
                v = self.run_ctrl & 0xF
            elif addr == 0x04:
                v = 0
            elif addr == 0x05:
                rx_ne = sum((1 if self.rx_fifos[e] else 0) << e for e in range(3))
                tx_fl = sum((1 if len(self.tx_fifos[e]) >= self.fd else 0) << e for e in range(3))
                v = (rx_ne << 3) | tx_fl
            elif addr == 0x06:
                v = self.bx.bo_val((self.run_ctrl >> 3) & 1)
            elif addr == 0x07:
                tov = sum(self.tx_ovf[e] << e for e in range(3))
                rov = sum(self.rx_ovf[e] << e for e in range(3))
                v = (tov << 3) | rov
            else:
                v = 0
            self.last_ok, self.crc_err = 1, 0
            return bytes([v & 0xFF])

        if op == OP_LOAD:
            if len(frame) < 7:
                return bytes([RESP_BAD])
            addr = frame[1] | (frame[2] << 8)
            ln = frame[3] | (frame[4] << 8)
            payload = frame[5 : 5 + ln]
            # the host link streams bytes into bridge before CRC check
            stage = [0, 0, 0]
            for k, b in enumerate(payload):
                ma = (addr + k) & 0xFFFF
                if (ma >> 14) == 0:
                    lane = ma & 3
                    if lane < 3:
                        stage[lane] = b
                    else:
                        word = stage[0] | (stage[1] << 8) | (stage[2] << 16) | (b << 24)
                        self._write_word((ma >> 2) & 0xFFF, word)
            if crc16_ccitt_false(frame) == 0:
                self.last_ok, self.crc_err = 1, 0
                return bytes([RESP_OK])
            self.crc_err, self.last_ok = 1, 0
            return bytes([RESP_CRC])

        if op == OP_BREAD:
            if len(frame) != 7 or crc16_ccitt_false(frame) != 0:
                self.crc_err, self.last_ok = 1, 0
                return bytes([RESP_CRC])
            addr = frame[1] | (frame[2] << 8)
            ln = frame[3] | (frame[4] << 8)
            out = bytearray()
            for k in range(ln):
                ma = (addr + k) & 0xFFFF
                if (ma >> 14) == 0:
                    rw = self._read_word((ma >> 2) & 0xFFF)
                    out.append((rw >> (8 * (ma & 3))) & 0xFF)
                else:
                    out.append(0)
            crc = crc16_ccitt_false(out)
            self.last_ok, self.crc_err = 1, 0
            return bytes(out) + bytes([crc >> 8, crc & 0xFF, RESP_OK])

        self.last_ok = 0
        return bytes([RESP_BAD])

    def step(self, ui_in6=0, uio_in=0):
        """Advance chip by 1 system clock and return uo_out[5:0] AFTER the clock edge."""
        pi = self._pi()
        bx_run = (self.run_ctrl >> 3) & 1
        bo = self.bx.bo_val(bx_run)
        peer_sel = self.bx.peer

        # 24-net input pool: {bo[7:0], 1'b1, 1'b0, pi[13:0]}
        pool = (pi & 0x3FFF) | (0 << 14) | (1 << 15) | ((bo & 0xFF) << 16)
        e_s = []
        for e in range(3):
            s4 = 0
            for i in range(4):
                sel = (self.in_sel[e] >> (5 * i)) & 0x1F
                bit = ((pool >> sel) & 1) if sel < 24 else 0
                s4 |= bit << i
            e_s.append(s4)

        # Peer routing per engine (2 bits per engine in peer_sel[5:0])
        flags = [self.engines[e].flag0 for e in range(3)]
        peer_in = []
        for e in range(3):
            ps = (peer_sel >> (2 * e)) & 3
            if ps == 0:
                peer_in.append(flags[(e + 2) % 3])
            elif ps == 1:
                peer_in.append(flags[(e + 1) % 3])
            elif ps == 2:
                peer_in.append((bo >> e) & 1)
            else:
                peer_in.append((bo >> 3) & 1)

        # Evaluate engines combinationally
        combs = []
        for e in range(3):
            c_run = (self.run_ctrl >> e) & 1
            frdy = 1 if self.tx_fifos[e] else 0
            combs.append(self.engines[e].eval_comb(e_s[e], c_run, 0, frdy, peer_in[e]))

        # Output pad matrix (22-net src = {1'b1, 1'b0, bo[7:0], eng_d[11:0]})
        eng_d = 0
        eng_oe = 0
        for e in range(3):
            pd = combs[e]["pout_d"] if self.fast_pad else self.engines[e].pout
            poe = combs[e]["poe_d"] if self.fast_pad else self.engines[e].poe
            eng_d |= (pd & 0xF) << (4 * e)
            eng_oe |= (poe & 0xF) << (4 * e)
        src = eng_d | ((bo & 0xFF) << 12) | (0 << 20) | (1 << 21)

        nxt_uio_out, nxt_uio_oe, nxt_uo6 = 0, 0, 0
        for i in range(8):
            od = (self.uio_cfg[i] >> 5) & 1
            osel = self.uio_cfg[i] & 0x1F
            md = ((src >> osel) & 1) if osel < 22 else 0
            om = self.oe_mode[i]
            if om == 0:
                moe = 0
            elif om == 1:
                moe = 1
            elif om == 2:
                moe = ((eng_oe >> osel) & 1) if osel < 12 else 0
            else:
                moe = (bo >> (4 + (i % 4))) & 1
            if (not od) and md:
                nxt_uio_out |= 1 << i
            if moe and not (od and md):
                nxt_uio_oe |= 1 << i
        for i in range(6):
            osel = self.uo_sel[i] & 0x1F
            md = ((src >> osel) & 1) if osel < 22 else 0
            if self.uo_en[i] and md:
                nxt_uo6 |= 1 << i

        # Build bx_block 30-bit eng bus BEFORE edge: {rx_push_q, tx_pull_q, match2_q, rx_avail, tx_empty, flag0, pout[3:0]}
        eng_bits = [0] * 30
        for e in range(3):
            pout = self.engines[e].pout
            for b in range(4):
                eng_bits[10 * e + b] = (pout >> b) & 1
            eng_bits[10 * e + 4] = self.engines[e].flag0
            eng_bits[10 * e + 5] = 0 if self.tx_fifos[e] else 1
            eng_bits[10 * e + 6] = 1 if self.rx_fifos[e] else 0
            eng_bits[10 * e + 7] = self.match2_q[e]
            eng_bits[10 * e + 8] = self.tx_pull_q[e]
            eng_bits[10 * e + 9] = self.rx_push_q[e]
        pi_bits = [(pi >> i) & 1 for i in range(14)]
        self.bx.step(pi_bits, eng_bits, run=bx_run, soft_rst=0)

        # Commit FIFO pushes/pops & engine edges
        pushes = []
        tx_words = [self.tx_fifos[e][0] if self.tx_fifos[e] else 0 for e in range(3)]
        for e in range(3):
            c_run = (self.run_ctrl >> e) & 1
            pull = int(bool(combs[e]["rhit"] and combs[e]["ract"] == 2))
            push = int(bool(combs[e]["rhit"] and combs[e]["ract"] == 1))
            pushes.append((push, self.engines[e].rx_sr))
            self.match2_q[e] = combs[e]["match2"]
            self.tx_pull_q[e] = pull
            self.rx_push_q[e] = push
            if pull and self.tx_fifos[e]:
                self.tx_fifos[e].popleft()
            self.engines[e].commit_edge(e_s[e], c_run, 0, tx_words[e], combs[e])

        # Spec 5.6.1: rx_push always fills own RX FIFO, and any piped destination TX FIFO
        for e in range(3):
            if pushes[e][0]:
                if len(self.rx_fifos[e]) < self.fd:
                    self.rx_fifos[e].append(pushes[e][1])
                else:
                    self.rx_ovf[e] = 1
        for d in range(3):
            psrc = (self.pipe_cfg >> (2 * d)) & 3
            if psrc != 0 and pushes[psrc - 1][0]:
                if len(self.tx_fifos[d]) < self.fd:
                    self.tx_fifos[d].append(pushes[psrc - 1][1])
                else:
                    self.tx_ovf[d] = 1

        # Advance input synchronizers & filter
        raw_pads = ((ui_in6 & 0x3F) << 8) | (uio_in & 0xFF)
        nxt_filt = (self.h1 & self.h0 & self.s2) | (self.filt & (self.h1 | self.h0 | self.s2))
        self.filt = nxt_filt & 0x3FFF
        self.h1 = self.h0
        self.h0 = self.s2
        self.s2 = self.s1
        self.s1 = raw_pads

        self.uio_out = nxt_uio_out
        self.uio_oe = nxt_uio_oe
        self.uo_out6 = nxt_uo6
        return self.uo_out6
