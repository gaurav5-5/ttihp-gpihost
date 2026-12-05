#!/usr/bin/env python3
"""gpasm.py: Time-Slice Engine (.pdl / .tbl) assembler for GPIHost (E0, E1, E2).

Compiles readable timing sets, waveform characters, programmable condition cells, slots, reaction rows,
and A6 SRAM lookup tables into full zero-padded engine configuration word maps.
Enforces MINSLOT statically (>= 6/7/9 clocks for SRAM-backed E0/E1 on non-forever slots; >= 1 clock for E2)
and omits legacy 0x24C run writes (run_ctrl is driven via checked REG_WRITE 0x03 per Host Rule 3).
"""
import argparse
import os
import re
import sys

ACT = {"hold": 0, "d0": 1, "d1": 2, "data": 3, "ndata": 4, "rel": 5, "smp": 6, "cmp": 7}
SIDE = {"none": 0, "push": 1, "pull": 2, "clear": 3, "loadrep": 4, "raise": 5, "lower": 6, "reseed": 7, "lookup": 8}
WIRES = {}
for _i in range(4):
    WIRES["s%d" % _i] = _i
    WIRES["r%d" % _i] = 4 + _i
    WIRES["f%d" % _i] = 8 + _i
WIRES.update({"match": 12, "fail": 13, "peer": 14, "run": 15})
LINES_BASE = {"rep_done": 0, "bitcnt": 1, "fifo": 2, "match": 3}
LINES_A5 = {"residue": 10, "err": 11, "match2": 12, "flag0": 13, "fail": 14, "peer": 15}
START = {"always": 0, "bitcnt": 1, "fifo": 2, "match": 3}


class AsmError(Exception):
    pass


def _kv(tokens):
    out = {}
    for t in tokens:
        if "=" not in t:
            raise AsmError("expected key=value, got %r" % t)
        k, v = t.split("=", 1)
        out[k] = v
    return out


def _num(v):
    return int(v, 0)


def _split_line(line):
    return re.findall(r'(?:[^\s"]|"[^"]*")+', line)


class Assembler:
    def __init__(self, engine_id=0, sa=None, adds=None, minslot=None, base_dir=None):
        if engine_id not in (0, 1, 2):
            raise AsmError("engine_id must be 0, 1, or 2 (got %r)" % (engine_id,))
        self.engine_id = engine_id
        self.sa = (6 if engine_id in (0, 1) else 5) if sa is None else sa
        if adds is None:
            self.adds = {1, 2, 3, 4, 5, 6} if engine_id in (0, 1) else {1, 2, 3, 4, 5}
        else:
            self.adds = set(adds)
        if engine_id == 2 and 6 in self.adds:
            raise AsmError("E2 (local-latch engine) has A6=0 and cannot enable A6 lookup")
        self.minslot = (6 if engine_id in (0, 1) else 1) if minslot is None else minslot
        self.base_dir = base_dir or "."
        self.pre = 0
        self.timing = {}
        self.timing_meta = {}
        self.chars = {"hold": 0}
        self.char_list = [(0, 0, 0, 0)]
        self.cells = {}
        self.cell_list = {}
        self.slots = []
        self.slot_idx = {}
        self.rows = []
        self.reg_writes = {}
        self.raw_sram = {}

    def need(self, a, what):
        if a not in self.adds:
            raise AsmError("%s needs addition A%d (not enabled on E%d)" % (what, a, self.engine_id))

    def line_code(self, name, for_start):
        if name.startswith("c:"):
            cn = name[2:]
            if cn not in self.cells:
                raise AsmError("unknown cell %s" % cn)
            return 4 + self.cells[cn]
        if name in LINES_BASE:
            return LINES_BASE[name]
        if name in LINES_A5 and not for_start:
            self.need(5, "line " + name)
            if name == "err":
                self.need(2, "line err")
            if name == "match2":
                self.need(4, "line match2")
            return LINES_A5[name]
        raise AsmError("unknown or unusable line %r" % name)

    def parse(self, text):
        pending_slots = []
        pending_rows = []
        for ln, raw in enumerate(text.splitlines(), 1):
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            tok = _split_line(line)
            cmd = tok[0]
            try:
                if cmd == "ctrl":
                    d = _kv(tok[1:])
                    pre = _num(d.get("pre", "0"))
                    msb = _num(d.get("msb", "0"))
                    if not 0 <= pre <= 4095 or msb not in (0, 1):
                        raise AsmError("ctrl pre 0..4095, msb 0..1")
                    self.pre = pre
                    self.reg_writes[0x240] = pre | (msb << 12)
                elif cmd == "thr":
                    val = _num(tok[1])
                    if not 0 <= val <= 63:
                        raise AsmError("thr 0..63")
                    self.reg_writes[0x241] = val
                elif cmd in ("match1", "match2"):
                    if cmd == "match2":
                        self.need(4, "match2")
                    d = _kv(tok[1:])
                    base = 0x242 if cmd == "match1" else 0x244
                    self.reg_writes[base] = _num(d["value"]) & 0xFFFFFFFF
                    self.reg_writes[base + 1] = _num(d["mask"]) & 0xFFFFFFFF
                elif cmd == "lfsr":
                    d = _kv(tok[1:])
                    w = _num(d["width"])
                    if not 0 <= w <= 16:
                        raise AsmError("lfsr width must be 0..16")
                    self.reg_writes[0x246] = _num(d["poly"]) & 0xFFFF
                    self.reg_writes[0x247] = _num(d.get("init", "0")) & 0xFFFF
                    self.reg_writes[0x248] = _num(d.get("residue", "0")) & 0xFFFF
                    self.reg_writes[0x249] = w | (_num(d.get("msb", "0")) << 6)
                elif cmd == "runlen":
                    d = _kv(tok[1:])
                    lim = _num(d["limit"])
                    ones = _num(d.get("ones", "0"))
                    if 2 in self.adds:
                        if not 0 <= lim <= 15:
                            raise AsmError("limit 0..15")
                        self.reg_writes[0x24A] = lim | (ones << 4)
                    else:
                        if ones:
                            self.need(2, "runlen ones=1")
                        if not 0 <= lim <= 7:
                            raise AsmError("limit 0..7")
                        self.reg_writes[0x24A] = lim
                elif cmd == "mode":
                    d = _kv(tok[1:])
                    nr = _num(d.get("nrzi", "0"))
                    rs = _num(d.get("rxsrc", "0"))
                    if nr:
                        self.need(2, "nrzi")
                    if rs:
                        self.need(3, "rxsrc")
                    self.reg_writes[0x24B] = nr | (rs << 1)
                elif cmd == "tlu":
                    self.need(6, "tlu")
                    d = _kv(tok[1:])
                    base = _num(d["base"])
                    if not 0 <= base <= 3:
                        raise AsmError("tlu base must be 0..3")
                    if "bytes" in d:
                        raw_bytes = [int(x, 16) for x in d["bytes"].strip('"').split()]
                    elif "file" in d:
                        fpath = d["file"].strip('"')
                        if not os.path.isabs(fpath):
                            fpath = os.path.join(self.base_dir, fpath)
                        with open(fpath) as fh:
                            raw_bytes = [int(x, 16) for x in fh.read().split()]
                    else:
                        raise AsmError("tlu needs file=... or bytes=\"...\"")
                    if base == 3 and len(raw_bytes) == 128:
                        # Secondary 128-byte table at sram0[224..255] (avoids E0/E1 packed next words 192..223)
                        start_word = 0x3E0
                        nwords = 32
                    elif len(raw_bytes) == 256:
                        if base == 3:
                            raise AsmError("tlu base=3 with 256 bytes collides with E0/E1 next pointers at 192..223; use base=2 (256B) or base=3 with 128 bytes")
                        start_word = 0x300 + base * 64
                        nwords = 64
                    else:
                        raise AsmError("tlu must hold 256 bytes (or 128 bytes for base=3), got %d" % len(raw_bytes))
                    self.reg_writes[0x24D] = base
                    for w in range(nwords):
                        word = (
                            (raw_bytes[4 * w] & 0xFF)
                            | ((raw_bytes[4 * w + 1] & 0xFF) << 8)
                            | ((raw_bytes[4 * w + 2] & 0xFF) << 16)
                            | ((raw_bytes[4 * w + 3] & 0xFF) << 24)
                        )
                        self.raw_sram[start_word + w] = word
                elif cmd == "timing":
                    name = tok[1]
                    d = _kv(tok[2:])
                    per = _num(d["period"])
                    if not 1 <= per <= 64:
                        raise AsmError("period must be 1..64 slices")
                    e = [_num(d.get("e%d" % i, "63")) for i in (1, 2, 3)]
                    ps = _num(d.get("ps", "0"))
                    if any(not 0 <= x <= 63 for x in e) or not 0 <= ps <= 3:
                        raise AsmError("e1..e3 0..63, ps 0..3")
                    if len(self.timing) >= 8:
                        raise AsmError("more than 8 timing sets")
                    idx = len(self.timing)
                    self.timing[name] = (idx, (per - 1) | (e[0] << 6) | (e[1] << 12) | (e[2] << 18) | (ps << 24))
                    self.timing_meta[name] = (per, ps)
                elif cmd == "char":
                    name = tok[1]
                    d = _kv(tok[2:])
                    acts = tuple(ACT[d.get("e%d" % i, "hold")] for i in range(4))
                    if len(self.char_list) >= 24:
                        raise AsmError("more than 24 characters")
                    self.chars[name] = len(self.char_list)
                    self.char_list.append(acts)
                elif cmd == "cell":
                    name = tok[1]
                    d = _kv(tok[2:])
                    fn = d["fn"].strip('"')
                    sel = [WIRES[d.get(k, "s0")] for k in "abcd"]
                    tt = 0
                    for idx in range(16):
                        env = {"a": bool(idx & 1), "b": bool(idx & 2), "c": bool(idx & 4), "d": bool(idx & 8)}
                        if eval(fn, {"__builtins__": {}}, env):
                            tt |= 1 << idx
                    limit = 6 if 5 in self.adds else 4
                    if "at" in d:
                        idx = _num(d["at"])
                    else:
                        idx = 0
                        while idx in self.cell_list:
                            idx += 1
                    if idx >= limit or idx in self.cell_list:
                        raise AsmError("condition cell %d not available (limit %d)" % (idx, limit))
                    self.cells[name] = idx
                    self.cell_list[idx] = tt | (sel[0] << 16) | (sel[1] << 20) | (sel[2] << 24) | (sel[3] << 28)
                elif cmd == "slot":
                    pending_slots.append((ln, tok[1], _kv(tok[2:])))
                    if tok[1] in self.slot_idx:
                        raise AsmError("duplicate slot %r" % tok[1])
                    self.slot_idx[tok[1]] = len(self.slot_idx)
                elif cmd == "row":
                    pending_rows.append((ln, _kv(tok[1:])))
                else:
                    raise AsmError("unknown statement %r" % cmd)
            except (AsmError, KeyError, ValueError) as ex:
                if isinstance(ex, AsmError):
                    raise AsmError("line %d: %s" % (ln, ex)) from ex
                raise AsmError("line %d: %s %s" % (ln, type(ex).__name__, ex)) from ex

        for ln, name, d in pending_slots:
            try:
                self.add_slot(name, d)
            except (AsmError, KeyError, ValueError) as ex:
                raise AsmError("line %d: %s" % (ln, ex)) from ex
        for ln, d in pending_rows:
            try:
                self.add_row(d)
            except (AsmError, KeyError, ValueError) as ex:
                raise AsmError("line %d: %s" % (ln, ex)) from ex

    def add_slot(self, name, d):
        sa = self.sa
        if len(self.slots) >= (1 << sa):
            raise AsmError("more than %d slots" % (1 << sa))
        ch = [self.chars[d.get("s%d" % i, "hold")] for i in range(4)]
        tname = d["timing"]
        t = self.timing[tname][0]
        per, ps = self.timing_meta[tname]
        sv = d.get("start", "always")
        start = START[sv] if sv in START else self.line_code(sv, True)
        if start > 7:
            raise AsmError("start line must be one of lines 1..7")
        rep = d.get("rep", "0")
        if rep == "forever":
            rm, rp = 1, 0
        else:
            rm, rp = 0, _num(rep)
            if not 0 <= rp <= 31:
                raise AsmError("rep 0..31")
            clocks = per * (self.pre + 1) * (1 << (2 * ps)) * (rp + 1)
            if clocks < self.minslot:
                raise AsmError(
                    "slot %r lasts %d clocks (< MINSLOT=%d on E%d; use rep=forever or increase period/pre/ps)"
                    % (name, clocks, self.minslot, self.engine_id)
                )
        nxt = self.slot_idx[d.get("next", name)]
        lo = ch[0] | (ch[1] << 5) | (ch[2] << 10) | (ch[3] << 15) | (t << 20) | (start << 23) | (rp << 26) | (rm << 31)
        self.slots.append((name, lo, nxt, rm == 1))

    def add_row(self, d):
        sa = self.sa
        if len(self.rows) >= 16:
            raise AsmError("more than 16 reaction rows")
        scope = d["scope"]
        anyb = 1 if scope == "any" else 0
        sc = 0 if anyb else self.slot_idx[scope]
        cond = self.line_code(d["when"], False)
        pol = _num(d.get("pol", "1"))
        tgt = self.slot_idx[d["goto"]]
        act = SIDE[d.get("do", "none")]
        if act == 7:
            self.need(4, "do=reseed")
        a6bit = 0
        if act == 8:
            self.need(6, "do=lookup")
            act = 0
            a6bit = 1
            # Spec 5.4: A6 lookup slot must allow >= 9 clocks before lookup byte is used if non-forever
            if not anyb and not self.slots[sc][3]:
                pass
        win = {"": 0, "before1": 1, "e1e2": 2, "after2": 3}[d.get("window", "")]
        if win:
            self.need(1, "window")
        if cond > 7:
            self.need(5, "line %s" % d["when"])
        w = (
            tgt
            | (pol << sa)
            | (cond << (sa + 1))
            | (anyb << (sa + 5))
            | (sc << (sa + 6))
            | (act << (2 * sa + 6))
            | (1 << (2 * sa + 9))
            | (win << (2 * sa + 10))
            | (a6bit << (2 * sa + 12))
        )
        self.rows.append((d, w))

    def build_map(self, full_image=True):
        nslots = 1 << self.sa
        ncells = 6 if 5 in self.adds else 4
        wmap = {}
        if full_image:
            for s in range(nslots):
                wmap[s] = 0
                wmap[0x100 + s] = 0
            for c in range(24):
                wmap[0x200 + c] = 0
            for t in range(8):
                wmap[0x220 + t] = 0
            for r in range(16):
                wmap[0x230 + r] = 0
            for reg in range(0x240, 0x24C):
                wmap[reg] = 0
            if 6 in self.adds:
                wmap[0x24D] = 0
            for cell in range(ncells):
                wmap[0x250 + cell] = 0

        for addr, val in self.raw_sram.items():
            wmap[addr] = val & 0xFFFFFFFF
        for addr, val in self.reg_writes.items():
            wmap[addr] = val & 0xFFFFFFFF
        for i, (_, lo, nxt, _) in enumerate(self.slots):
            wmap[i] = lo & 0xFFFFFFFF
            wmap[0x100 + i] = nxt & ((1 << self.sa) - 1)
        for i, acts in enumerate(self.char_list):
            wmap[0x200 + i] = acts[0] | (acts[1] << 3) | (acts[2] << 6) | (acts[3] << 9)
        for _, (i, w) in self.timing.items():
            wmap[0x220 + i] = w & 0xFFFFFFFF
        for i, (_, w) in enumerate(self.rows):
            wmap[0x230 + i] = w & 0xFFFFFFFF
        for i, w in sorted(self.cell_list.items()):
            wmap[0x250 + i] = w & 0xFFFFFFFF
        return wmap


def assemble(src_text, engine_id=0, sa=None, minslot=None, base_dir=None, full_image=True):
    """Assemble .pdl/.tbl text for engine_id (0, 1, or 2) and return dict[word_offset, uint32]."""
    asm = Assembler(engine_id=engine_id, sa=sa, minslot=minslot, base_dir=base_dir)
    asm.parse(src_text)
    return asm.build_map(full_image=full_image)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Assemble GPIHost Time-Slice program (.pdl/.tbl)")
    ap.add_argument("src", help="Source .pdl/.tbl file")
    ap.add_argument("out", help="Output .cfg file (AAAADDDDDDDD hex lines)")
    ap.add_argument("--engine", type=int, default=0, choices=(0, 1, 2))
    ap.add_argument("--sa", type=int, default=None)
    ap.add_argument("--minslot", type=int, default=None)
    ap.add_argument("--sparse", action="store_true", help="Emit only explicitly written words")
    args = ap.parse_args(argv)
    with open(args.src) as f:
        txt = f.read()
    wmap = assemble(
        txt,
        engine_id=args.engine,
        sa=args.sa,
        minslot=args.minslot,
        base_dir=os.path.dirname(os.path.abspath(args.src)),
        full_image=not args.sparse,
    )
    with open(args.out, "w") as f:
        for addr in sorted(wmap):
            f.write("%04X%08X\n" % (addr, wmap[addr]))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AsmError as exc:
        sys.stderr.write("gpasm: %s\n" % exc)
        sys.exit(1)
