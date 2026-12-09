#!/usr/bin/env python3
"""bxmap.py: Verilog-to-LUT4 compiler for GPIHost's bx_block.

Maps one Verilog module onto the fabric described by an arch.json (see arch/):
  - Supports the multi-lane feedback table (`arch["lane_src"][k]`, 4 feedbacks/lane on K=16 & K=8)
  - Supports 3-engine 60-net (K=16) and 28-net (K=8) external signal pools and `peer_sel` (0x130)
  - Stages Yosys runs under workspace-local `.yosys_tmp` so `/tmp` inputs work cleanly with YoWASP Yosys
  - Runs 600-cycle equivalence simulation against an exact `bx_block` model before returning
  - Returns full zero-padded `dict[word_offset, uint32]` when `full_image=True`
"""
import argparse
import copy
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile

def _find_yosys():
    for name in ("yowasp-yosys", "yosys"):
        beside = os.path.join(os.path.dirname(sys.executable), name)
        if os.path.isfile(beside) and os.access(beside, os.X_OK):
            return beside
        found = shutil.which(name)
        if found:
            return found
    return None


def _is_tmp_path(p):
    rp = os.path.realpath(p)
    return rp == "/tmp" or rp.startswith("/tmp/")


def _pick_staging_parent(outdir=None):
    """Pick a writable staging parent directory outside /tmp (required by YoWASP) and outside the package tree."""
    candidates = []
    if outdir is not None:
        candidates.append(os.path.abspath(outdir))
    try:
        candidates.append(os.path.abspath(os.getcwd()))
    except OSError:
        pass
    for c in candidates:
        if not _is_tmp_path(c) and os.path.isdir(c) and os.access(c, os.W_OK):
            return c
    cache_dir = os.path.join(os.path.expanduser("~"), ".cache", "gpihost")
    if not _is_tmp_path(cache_dir):
        os.makedirs(cache_dir, exist_ok=True)
        return cache_dir
    return os.path.abspath(os.getcwd())


YOSYS = _find_yosys()
SPEC_ENG = ["pout0", "pout1", "pout2", "pout3", "flag0", "tx_empty", "rx_avail", "match2_q", "tx_pull_q", "rx_push_q"]


class MapError(Exception):
    pass


def run_yosys(files, top, outdir, lut=4):
    """Run YoWASP Yosys in a writable directory outside /tmp without writing into the package folder."""
    yosys_bin = _find_yosys() or YOSYS
    os.makedirs(outdir, exist_ok=True)
    ws_base = _pick_staging_parent(outdir)
    with tempfile.TemporaryDirectory(dir=ws_base, prefix=".yosys_map_") as stage:
        staged_files = []
        for idx, f in enumerate(files):
            dst = os.path.join(stage, "%d_%s" % (idx, os.path.basename(f)))
            shutil.copy(f, dst)
            staged_files.append(dst)
        js = os.path.join(stage, "netlist.json")
        ys = os.path.join(stage, "map.ys")
        stat_p = os.path.join(stage, "yosys_stat.txt")
        lines = ["read_verilog %s" % p for p in staged_files] + [
            "hierarchy -check -top %s" % top,
            "synth -top %s -flatten -nofsm -run begin:fine" % top,
            "opt -fast -full",
            "techmap",
            "opt -fast",
            "dfflegalize -cell $_DFF_PN0_ x -cell $_DFF_PN1_ x",
            "abc -lut %d" % lut,
            "opt_clean",
            "check -assert",
            "tee -o %s stat" % stat_p,
            "write_json %s" % js,
        ]
        with open(ys, "w") as fh:
            fh.write("\n".join(lines) + "\n")
        if not yosys_bin:
            raise MapError("yosys not found: put yowasp-yosys or yosys on PATH")
        r = subprocess.run([yosys_bin, ys], capture_output=True, text=True)
        with open(os.path.join(outdir, "yosys.log"), "w") as fh:
            fh.write(r.stdout + r.stderr)
        if r.returncode != 0:
            raise MapError("yosys failed, see %s/yosys.log" % outdir)
        out_js = os.path.join(outdir, "netlist.json")
        shutil.copy(js, out_js)
        return out_js


class Net:
    pass


def load_netlist(js, top):
    with open(js) as fh:
        d = json.load(fh)
    if top not in d["modules"]:
        raise MapError("top module %r not found in netlist" % top)
    mod = d["modules"][top]
    n = Net()
    n.luts = []
    n.ffs = []
    n.ports_in = {}
    n.ports_out = {}
    for name, p in mod["ports"].items():
        bits = p["bits"]
        for i, b in enumerate(bits):
            pn = name if len(bits) == 1 else "%s[%d]" % (name, i)
            if p["direction"] == "input":
                n.ports_in[pn] = b
            else:
                n.ports_out[pn] = b
    for cn, c in mod["cells"].items():
        t = c["type"]
        if t == "$lut":
            w = int(c["parameters"]["WIDTH"], 2) if isinstance(c["parameters"]["WIDTH"], str) else c["parameters"]["WIDTH"]
            lutstr = c["parameters"]["LUT"]
            if isinstance(lutstr, int):
                lutstr = format(lutstr, "0%db" % (1 << w))
            tt = [int(lutstr[-1 - i]) for i in range(1 << w)]
            n.luts.append({"name": cn, "out": c["connections"]["Y"][0], "ins": list(c["connections"]["A"]), "tt": tt})
        elif t in ("$_DFF_PN0_", "$_DFF_PN1_"):
            cc = c["connections"]
            n.ffs.append({"name": cn, "d": cc["D"][0], "q": cc["Q"][0], "rst1": t.endswith("PN1_"), "clk": cc["C"][0], "rst": cc["R"][0]})
        elif t == "$scopeinfo":
            continue
        else:
            raise MapError("netlist cell %s of type %s is not a LUT or async-reset flip-flop" % (cn, t))
    if "clk" not in n.ports_in or "rst_n" not in n.ports_in:
        raise MapError("design needs ports named clk and rst_n")
    n.clk = n.ports_in["clk"]
    n.rst = n.ports_in["rst_n"]
    for f in n.ffs:
        if f["clk"] != n.clk:
            raise MapError("flip-flop %s is not clocked by clk" % f["name"])
        if f["rst"] != n.rst:
            raise MapError("flip-flop %s is not reset by rst_n" % f["name"])
    return n


class Cell:
    def __init__(self, cid, kind):
        self.cid = cid
        self.kind = kind
        self.ins = []
        self.tt = [0] * 16
        self.has_ff = False
        self.inv_q = False
        self.out_name = None
        self.lvl_min = 0


def pack(n, pinmap):
    bit_lut = {lu["out"]: i for i, lu in enumerate(n.luts)}
    bit_ff = {f["q"]: i for i, f in enumerate(n.ffs)}
    in_bits = {}
    for port, ext in pinmap["in"].items():
        if port not in n.ports_in:
            raise MapError("pin map names input port %s, which design does not have" % port)
        in_bits[n.ports_in[port]] = ext
    cells = []
    lut_cell = {}
    ff_cell = {}
    for i, lu in enumerate(n.luts):
        c = Cell(len(cells), "lut")
        c.out_name = "lut%d" % i
        cells.append(c)
        lut_cell[i] = c
    lut_has_ff = {}
    for fi, f in enumerate(n.ffs):
        d = f["d"]
        if d in bit_lut and bit_lut[d] not in lut_has_ff:
            li = bit_lut[d]
            lut_has_ff[li] = fi
            c = lut_cell[li]
            c.has_ff = True
            c.inv_q = f["rst1"]
            ff_cell[fi] = c
        else:
            c = Cell(len(cells), "buf")
            c.has_ff = True
            c.inv_q = f["rst1"]
            c.out_name = "ffbuf%d" % fi
            cells.append(c)
            ff_cell[fi] = c

    def key_of(bit):
        if bit == "0" or bit == "1":
            return (("const", int(bit)), False)
        if bit in in_bits:
            if in_bits[bit] in ("const0", "const1"):
                return (("const", int(in_bits[bit][-1])), False)
            return (("ext", in_bits[bit]), False)
        if bit in bit_ff:
            c = ff_cell[bit_ff[bit]]
            return (("q", c.cid), c.inv_q)
        if bit in bit_lut:
            lc = lut_cell[bit_lut[bit]]
            return (("l", lc.cid), lc.inv_q and lc.has_ff)
        raise MapError("net %s has no driver (unbound input port?)" % bit)

    for i, lu in enumerate(n.luts):
        c = lut_cell[i]
        cur_keys, cur_inv = [], []
        for b in lu["ins"]:
            k, inv = key_of(b)
            cur_keys.append(k)
            cur_inv.append(inv)
        cur_tt = list(lu["tt"])
        # Fold constants
        changed = True
        while changed:
            changed = False
            for pos, k in enumerate(cur_keys):
                if k[0] == "const":
                    v = k[1]
                    w = len(cur_keys)
                    new_tt = []
                    for idx in range(1 << (w - 1)):
                        lo = idx & ((1 << pos) - 1)
                        hi = idx >> pos
                        full = lo | (v << pos) | (hi << (pos + 1))
                        new_tt.append(cur_tt[full])
                    cur_tt = new_tt
                    del cur_keys[pos]
                    del cur_inv[pos]
                    changed = True
                    break
        # Apply inverted inputs
        w = len(cur_keys)
        if any(cur_inv):
            new_tt = []
            for idx in range(1 << w):
                full = idx
                for pos in range(w):
                    if cur_inv[pos]:
                        full ^= 1 << pos
                new_tt.append(cur_tt[full])
            cur_tt = new_tt
        # Merge duplicate keys if any
        changed = True
        while changed:
            changed = False
            seen = {}
            for pos, k in enumerate(cur_keys):
                if k in seen:
                    p0 = seen[k]
                    w = len(cur_keys)
                    new_tt = []
                    for idx in range(1 << (w - 1)):
                        lo = idx & ((1 << pos) - 1)
                        hi = idx >> pos
                        b0 = (lo >> p0) & 1
                        full = lo | (b0 << pos) | (hi << (pos + 1))
                        new_tt.append(cur_tt[full])
                    cur_tt = new_tt
                    del cur_keys[pos]
                    changed = True
                    break
                seen[k] = pos
        if len(cur_keys) > 4:
            raise MapError("LUT with more than 4 inputs")
        c.ins = cur_keys
        c.tt = [cur_tt[idx & ((1 << len(cur_keys)) - 1)] for idx in range(16)]
        if c.has_ff and c.inv_q:
            c.tt = [1 - v for v in c.tt]

    for fi, f in enumerate(n.ffs):
        c = ff_cell[fi]
        if c.kind == "buf":
            k, inv = key_of(f["d"])
            if k[0] == "const":
                v = k[1] ^ (1 if c.inv_q else 0)
                c.ins = []
                c.tt = [v] * 16
            else:
                c.ins = [k]
                ident = [idx & 1 for idx in range(16)]
                if inv != c.inv_q:
                    ident = [1 - v for v in ident]
                c.tt = ident

    outs = {}
    for port, bo in pinmap["out"].items():
        if port not in n.ports_out:
            raise MapError("pin map names output port %s, which design does not have" % port)
        b = n.ports_out[port]
        if b in bit_ff:
            c = ff_cell[bit_ff[b]]
            if c.inv_q:
                raise MapError("output %s resets to 1: stored inverted, not directly usable on bo" % port)
            outs[port] = (c.cid, bo)
        else:
            raise MapError("output %s is not a flip-flop output; bx_block outputs are registered" % port)
    return cells, outs


def collapse_luts(cells):
    """Fold combinational LUT producers ('l', pid) into consumers whenever merged distinct inputs <= 4.

    Never increases cell count (deletes producer if unreferenced and !has_ff) and strictly reduces lvl_min,
    unlocking level-0 placement for bo0/bo4 outputs!
    """
    by_id = {c.cid: c for c in cells}
    changed = True
    while changed:
        changed = False
        for c in list(cells):
            for pos, k in enumerate(c.ins):
                if k[0] != "l":
                    continue
                prod = by_id.get(k[1])
                if prod is None:
                    continue
                # If prod has an inverted FF, its LUT table was complemented; ('l', pid) in pack() accounted for it only via inv_q,
                # so skip folding if prod.has_ff and prod.inv_q.
                if prod.has_ff and prod.inv_q:
                    continue
                merged = []
                for x in c.ins[:pos] + prod.ins + c.ins[pos + 1 :]:
                    if x not in merged:
                        merged.append(x)
                if len(merged) > 4:
                    continue
                # Compose truth tables over merged (up to 4 inputs)
                new_tt = [0] * 16
                for idx in range(16):
                    val_map = {mk: (idx >> mi) & 1 for mi, mk in enumerate(merged)}
                    p_idx = 0
                    for pi, pk in enumerate(prod.ins):
                        p_idx |= val_map[pk] << pi
                    p_val = prod.tt[p_idx]
                    c_idx = 0
                    for ci, ck in enumerate(c.ins):
                        bit = p_val if ci == pos else val_map[ck]
                        c_idx |= bit << ci
                    new_tt[idx] = c.tt[c_idx]
                c.ins = merged
                c.tt = new_tt
                changed = True
                break
    # Prune dead combinational-only cells that have no FF and no remaining ('l', pid) readers
    live_l = {k[1] for c in cells for k in c.ins if k[0] == "l"}
    cells = [c for c in cells if c.has_ff or (c.cid in live_l)]
    # Renumber cids compactly 0..len-1
    remap = {c.cid: new_id for new_id, c in enumerate(cells)}
    for c in cells:
        c.cid = remap[c.cid]
        c.ins = [(k[0], remap[k[1]]) if k[0] in ("l", "q") else k for k in c.ins]
    return cells, remap


def replicate(cells, R):
    cells = [copy.deepcopy(c) for c in cells]
    cons = {}
    for c in cells:
        for idx, k in enumerate(c.ins):
            if k[0] == "l":
                cons.setdefault(k[1], []).append((c, idx))
    nxt = len(cells)
    made = 0
    for cid in sorted(cons):
        lst = cons[cid]
        if len(lst) <= R:
            continue
        src = cells[cid]
        for i in range(R, len(lst), R):
            cp = Cell(nxt, "lut")
            cp.ins = list(src.ins)
            cp.tt = list(src.tt)
            cp.out_name = "copy of %d" % cid
            cp.lvl_min = src.lvl_min
            cells.append(cp)
            for (c, idx) in lst[i : i + R]:
                c.ins[idx] = ("l", nxt)
            nxt += 1
            made += 1
    return cells, made


def comb_levels(cells, D):
    depth = {}

    def lv(cid, stack):
        if cid in depth:
            return depth[cid]
        if cid in stack:
            raise MapError("combinational loop through cell %d" % cid)
        m = 0
        for k in cells[cid].ins:
            if k[0] == "l":
                m = max(m, lv(k[1], stack + [cid]) + 1)
        depth[cid] = m
        return m

    for c in cells:
        lv(c.cid, [])
    for c in cells:
        c.lvl_min = depth[c.cid]
    mx = max(depth.values()) if depth else 0
    if mx > D - 1:
        raise MapError("combinational depth %d LUT levels exceeds block D=%d" % (mx + 1, D))
    return mx + 1


class Placer:
    ALL = frozenset([0, 1, 2, 3])

    def __init__(self, arch, cells, outs, seed):
        self.a = arch
        self.cells = cells
        self.outs = outs
        self.rng = random.Random(seed)
        N = arch["N"]
        self.N = N
        self.K = arch["K"]
        self.lvl = [arch["cells"][i]["lvl"] for i in range(N)]
        self.out_of = arch["out_of"]
        # multi-lane feedback: cell j can drive any lane k where j in lane_src[k]
        self.cell_lanes = [[] for _ in range(N)]
        for k, srcs in enumerate(arch["lane_src"]):
            for j in srcs:
                self.cell_lanes[j].append(k)
        self.ent = []
        for i in range(N):
            d = {}
            for p in range(4):
                for e, net in enumerate(arch["cells"][i]["pins"][p]):
                    if net[0] in ("l", "q"):
                        d.setdefault((net[0], net[1]), []).append((p, e))
            self.ent.append(d)
        self.entp = [{k: frozenset(p for p, _ in v) for k, v in d.items()} for d in self.ent]
        self.vis = [{"l": [], "q": []} for _ in range(N)]
        self.seen_by = {}
        for i in range(N):
            for (kind, j) in self.ent[i]:
                self.vis[i][kind].append(j)
                self.seen_by.setdefault((kind, j), []).append(i)
        self.lane_pins = {}
        for p in range(4):
            for t, k in enumerate(arch["lane_vis"][p]):
                self.lane_pins.setdefault(k, []).append((p, arch["LOC"] + t))
        self.lane_pin_sets = {k: frozenset(p for p, _ in v) for k, v in self.lane_pins.items()}
        self.consumers = {c.cid: [] for c in cells}
        self.ext_users = {}
        for c in cells:
            for k in c.ins:
                if k[0] in ("l", "q"):
                    self.consumers[k[1]].append(c.cid)
                elif k[0] == "ext":
                    self.ext_users.setdefault(k[1], []).append(c.cid)
        self.ext_keys = sorted(self.ext_users)
        self.place = {}
        self.occ = {}
        self.elane = {}
        self.qlane = {}
        self.qneed = {}
        self.pcache = {}

    def pins_ok(self, keysets):
        n = len(keysets)
        if n <= 1:
            return n == 0 or bool(keysets[0])
        key = tuple(keysets)
        r = self.pcache.get(key)
        if r is not None:
            return r

        def rec(i, taken):
            if i == n:
                return True
            for p in keysets[i]:
                if not (taken >> p) & 1:
                    if rec(i + 1, taken | (1 << p)):
                        return True
            return False

        r = rec(0, 0)
        self.pcache[key] = r
        return r

    def q_needs(self, x):
        c = self.cells[x]
        pc = self.place[x]
        return [k[1] for k in c.ins if k[0] == "q" and ("q", self.place[k[1]]) not in self.entp[pc]]

    def node_cost(self, x):
        c = self.cells[x]
        pc = self.place[x]
        hard = 0
        soft = 0.0
        sets = []
        for k in c.ins:
            kind = k[0]
            if kind == "l":
                o = self.entp[pc].get(("l", self.place[k[1]]))
                if o is None:
                    hard += 1
                    sets.append(self.ALL)
                else:
                    sets.append(o)
            elif kind == "q":
                o = self.entp[pc].get(("q", self.place[k[1]]))
                lp = self.lane_pin_sets[self.qlane[k[1]]]
                if o is None:
                    soft += 0.6
                    sets.append(lp)
                elif self.qneed.get(k[1], 0) > 0:
                    sets.append(o | lp)
                else:
                    sets.append(o)
            else:
                soft += 0.6
                sets.append(self.lane_pin_sets[self.elane[k[1]]])
        if not self.pins_ok(sets):
            hard += 1
        return hard, soft

    def lane_hard(self):
        lanes = [self.qlane[j] for j, n in self.qneed.items() if n > 0]
        lanes += list(self.elane.values())
        return len(lanes) - len(set(lanes))

    def out_hard(self):
        hard = 0
        used = set()
        for _, (cid, bo) in self.outs.items():
            cl = self.out_of[self.place[cid]]
            if bo is not None and cl != bo:
                hard += 1
            if cl in used:
                hard += 1
            used.add(cl)
        return hard

    def global_hard(self):
        return self.lane_hard() + self.out_hard()

    def rebuild_qneed(self):
        self.qneed = {}
        for c in self.cells:
            for j in self.q_needs(c.cid):
                self.qneed[j] = self.qneed.get(j, 0) + 1

    def total(self):
        self.rebuild_qneed()
        h = self.global_hard()
        s = 0.0
        for c in self.cells:
            hh, ss = self.node_cost(c.cid)
            h += hh
            s += ss
        return h, s

    def pick_qlane(self, cid, pos):
        opts = self.cell_lanes[pos]
        used = set(self.elane.values()) | {self.qlane[j] for j in self.qlane if j != cid and self.qneed.get(j, 0) > 0}
        free_opts = [k for k in opts if k not in used]
        return self.rng.choice(free_opts if free_opts else opts)

    def initial(self):
        N = self.N
        free = {i: True for i in range(N)}
        order = sorted(self.cells, key=lambda c: c.lvl_min)
        for c in order:
            cand = [i for i in range(N) if free[i] and self.lvl[i] >= c.lvl_min]
            if not cand:
                raise MapError("more cells needed (%d) than block has at levels >= %d" % (len(self.cells), c.lvl_min))
            cols = [self.a["cells"][self.place[k[1]]]["col"] for k in c.ins if k[0] in ("l", "q") and k[1] in self.place]
            target = sum(cols) / len(cols) if cols else self.rng.random() * (self.a["M"] - 1)
            cand.sort(key=lambda i: (abs(self.a["cells"][i]["col"] - target) + 0.7 * (self.lvl[i] - c.lvl_min) + self.rng.random()))
            i = cand[0]
            self.place[c.cid] = i
            free[i] = False
        self.occ = {self.place[c.cid]: c.cid for c in self.cells}
        lanes = list(range(self.K))
        self.rng.shuffle(lanes)
        if len(self.ext_keys) > self.K:
            raise MapError("%d external nets used, block has %d lanes" % (len(self.ext_keys), self.K))
        for e, l in zip(self.ext_keys, lanes):
            self.elane[e] = l
        for c in self.cells:
            self.qlane[c.cid] = self.pick_qlane(c.cid, self.place[c.cid])

    def anneal(self, iters, t0=3.0, t1=0.05):
        h, s = self.total()
        cur = 10.0 * h + s
        best = cur
        best_state = (dict(self.place), dict(self.elane), dict(self.qlane))
        N = self.N
        ids = [c.cid for c in self.cells]

        def evaluate(aff):
            hh = self.global_hard()
            ss = 0.0
            for a in aff:
                h1, s1 = self.node_cost(a)
                hh += h1
                ss += s1
            return 10.0 * hh + ss

        def addq(aff, sign):
            for a in aff:
                for j in self.q_needs(a):
                    self.qneed[j] = self.qneed.get(j, 0) + sign

        for it in range(iters):
            t = t0 * (t1 / t0) ** (it / iters)
            rv = self.rng.random()
            if self.ext_keys and rv < 0.15:
                e = self.rng.choice(self.ext_keys)
                newl = self.rng.randrange(self.K)
                oldl = self.elane[e]
                if newl == oldl:
                    continue
                holder = next((e2 for e2, l2 in self.elane.items() if l2 == newl), None)
                aff = set(self.ext_users[e]) | (set(self.ext_users[holder]) if holder is not None else set())
                before = evaluate(aff)
                self.elane[e] = newl
                if holder is not None:
                    self.elane[holder] = oldl
                after = evaluate(aff)
                d = after - before
                if d <= 0 or self.rng.random() < pow(2.718281828, -d / t):
                    cur += d
                    if cur < best - 1e-9:
                        best = cur
                        best_state = (dict(self.place), dict(self.elane), dict(self.qlane))
                else:
                    self.elane[e] = oldl
                    if holder is not None:
                        self.elane[holder] = newl
                continue

            if rv < 0.25:
                q_cands = [j for j, n in self.qneed.items() if n > 0 and len(self.cell_lanes[self.place[j]]) > 1]
                if q_cands:
                    j = self.rng.choice(q_cands)
                    oldk = self.qlane[j]
                    newk = self.rng.choice(self.cell_lanes[self.place[j]])
                    if newk != oldk:
                        aff = set(self.consumers[j])
                        before = evaluate(aff)
                        self.qlane[j] = newk
                        after = evaluate(aff)
                        d = after - before
                        if d <= 0 or self.rng.random() < pow(2.718281828, -d / t):
                            cur += d
                            if cur < best - 1e-9:
                                best = cur
                                best_state = (dict(self.place), dict(self.elane), dict(self.qlane))
                        else:
                            self.qlane[j] = oldk
                        continue

            x = self.rng.choice(ids)
            old = self.place[x]
            target = self.rng.randrange(N)
            if self.rng.random() < 0.6:
                keys = [k for k in self.cells[x].ins if k[0] in ("l", "q")]
                if keys:
                    k = self.rng.choice(keys)
                    if self.rng.random() < 0.5:
                        cand = self.seen_by.get((k[0], self.place[k[1]]))
                        if cand:
                            target = self.rng.choice(cand)
                    else:
                        cand = self.vis[self.place[x]][k[0]]
                        if cand:
                            x = k[1]
                            old = self.place[x]
                            target = self.rng.choice(cand)
            if target == old or self.lvl[target] < self.cells[x].lvl_min:
                continue
            other = self.occ.get(target)
            if other is not None and self.lvl[old] < self.cells[other].lvl_min:
                continue
            aff = {x} | set(self.consumers[x])
            if other is not None:
                aff |= {other} | set(self.consumers[other])
            old_qx = self.qlane[x]
            old_qo = self.qlane[other] if other is not None else None
            before = evaluate(aff)
            addq(aff, -1)
            self.place[x] = target
            self.occ[target] = x
            self.qlane[x] = self.pick_qlane(x, target)
            if other is not None:
                self.place[other] = old
                self.occ[old] = other
                self.qlane[other] = self.pick_qlane(other, old)
            else:
                del self.occ[old]
            addq(aff, +1)
            after = evaluate(aff)
            d = after - before
            if d <= 0 or self.rng.random() < pow(2.718281828, -d / t):
                cur += d
                if cur < best - 1e-9:
                    best = cur
                    best_state = (dict(self.place), dict(self.elane), dict(self.qlane))
            else:
                addq(aff, -1)
                self.place[x] = old
                self.occ[old] = x
                self.qlane[x] = old_qx
                if other is not None:
                    self.place[other] = target
                    self.occ[target] = other
                    self.qlane[other] = old_qo
                else:
                    del self.occ[target]
                addq(aff, +1)
        self.place, self.elane, self.qlane = best_state
        self.occ = {v: k for k, v in self.place.items()}
        return self.total()[0]

    def route(self):
        lane_of_key = {}
        for e, l in self.elane.items():
            lane_of_key[("ext", e)] = l
        for j, n in self.qneed.items():
            if n > 0:
                lane_of_key[("q", j)] = self.qlane[j]
        if len(set(lane_of_key.values())) != len(lane_of_key):
            raise MapError("two nets share a lane")
        sel = {}
        for c in self.cells:
            pc = self.place[c.cid]
            choices = []
            for k in c.ins:
                ch = []
                if k[0] in ("l", "q"):
                    ch += self.ent[pc].get((k[0], self.place[k[1]]), [])
                    key = ("q", k[1]) if k[0] == "q" else None
                else:
                    key = ("ext", k[1])
                if key is not None and key in lane_of_key:
                    ch += self.lane_pins[lane_of_key[key]]
                choices.append(ch)
            res = self.assign_pins(choices)
            if res is None:
                raise MapError("cell %d: no pin assignment" % c.cid)
            sel[c.cid] = res
        return lane_of_key, sel

    def assign_pins(self, choices):
        n = len(choices)
        out = [None] * n

        def rec(i, taken):
            if i == n:
                return True
            for (p, e) in choices[i]:
                if not (taken >> p) & 1:
                    out[i] = (p, e)
                    if rec(i + 1, taken | (1 << p)):
                        return True
            return False

        return list(out) if rec(0, 0) else None


def solve(arch, cells, outs, seed0, tries, iters):
    last = None
    for t in range(tries):
        pl = Placer(arch, cells, outs, seed0 + t)
        pl.initial()
        rem = pl.anneal(iters)
        for _ in range(3):
            if rem == 0:
                break
            rem = pl.anneal(max(1000, iters // 2), t0=0.8, t1=0.05)
        if rem == 0:
            try:
                lane_of, sel = pl.route()
                return pl, lane_of, sel, t
            except MapError as e:
                last = str(e)
        else:
            last = "%d hard violations left" % rem
    raise MapError("no placement and route after %d tries (%s)" % (tries, last))


def make_config(arch, cells, pl, lane_of, sel, outs, peer_sel=0, full_image=True):
    N, K, SW, E = arch["N"], arch["K"], arch["SW"], arch["E"]
    ext_index = {n: i for i, n in enumerate(arch["ext"])}
    wmap = {}
    if full_image:
        for i in range(N):
            wmap[arch["addr"]["cell"] + i] = 0
        for k in range(K):
            wmap[arch["addr"]["lane"] + k] = 0
        for o in range(8):
            wmap[arch["addr"]["out"] + o] = 0
        wmap[arch["addr"]["peer"]] = 0

    for c in cells:
        i = pl.place[c.cid]
        pins_used = {p: (s, e) for s, (p, e) in enumerate(sel[c.cid])}
        tt_pins = [0] * 16
        for idx in range(16):
            slotval = 0
            for p in range(4):
                if p in pins_used and (idx >> p) & 1:
                    slotval |= 1 << pins_used[p][0]
            tt_pins[idx] = c.tt[slotval]
        w = sum(b << k for k, b in enumerate(tt_pins))
        for p in range(4):
            e = pins_used[p][1] if p in pins_used else 0
            w |= e << (16 + SW * p)
        wmap[arch["addr"]["cell"] + i] = w & 0xFFFFFFFF

    for key, k in lane_of.items():
        if key[0] == "ext":
            idx = ext_index[key[1]]
        else:
            j = pl.place[key[1]]
            idx = E + arch["lane_src"][k].index(j)
        wmap[arch["addr"]["lane"] + k] = idx

    bomap = {}
    for port, (cid, _) in outs.items():
        j = pl.place[cid]
        bo = arch["out_of"][j]
        bomap[port] = bo
        wmap[arch["addr"]["out"] + bo] = arch["out_src"][bo].index(j)

    wmap[arch["addr"]["peer"]] = peer_sel & 0x3F
    return wmap, bomap


def _ext_val(name, pi, prev, eng):
    if name.startswith("pi") and name.endswith("_rise"):
        i = int(name[2:-5])
        return pi[i] & (1 - prev[i])
    if name.startswith("pi") and name.endswith("_fall"):
        i = int(name[2:-5])
        return (1 - pi[i]) & prev[i]
    if name.startswith("pi"):
        return pi[int(name[2:])]
    e = int(name[1])
    b = SPEC_ENG.index(name[3:])
    return eng[10 * e + b]


class BxSimModel:
    """Exact cycle-accurate reference model of bx_block."""

    def __init__(self, arch, wmap=None):
        self.a = arch
        self.N, self.K = arch["N"], arch["K"]
        self.tt = [0] * self.N
        self.sel = [[0] * 4 for _ in range(self.N)]
        self.lsel = [0] * self.K
        self.osel = [0] * 8
        self.peer = 0
        self.q = [0] * self.N
        self.prev = [0] * arch["nedge"]
        self.order = sorted(range(self.N), key=lambda i: arch["cells"][i]["lvl"])
        if wmap:
            for addr, data in wmap.items():
                self.write(addr, data)

    def write(self, addr, data):
        SW, LW, OW = self.a["SW"], self.a["lane_w"], self.a["out_w"]
        if 0 <= addr < self.N:
            self.tt[addr] = data & 0xFFFF
            for p in range(4):
                self.sel[addr][p] = (data >> (16 + SW * p)) & ((1 << SW) - 1)
        elif 0x100 <= addr < 0x100 + self.K:
            self.lsel[addr - 0x100] = data & ((1 << LW) - 1)
        elif 0x120 <= addr < 0x128:
            self.osel[addr - 0x120] = data & ((1 << OW) - 1)
        elif addr == 0x130:
            self.peer = data & 0x3F

    def bo_val(self, run):
        v = 0
        for o in range(8):
            srcs = self.a["out_src"][o]
            s = self.osel[o]
            b = self.q[srcs[s]] if s < len(srcs) else 0
            v |= (b & (1 if run else 0)) << o
        return v

    def step(self, pi, eng, run=1, soft_rst=0):
        """Return bo byte BEFORE clock edge, and advance state at clock edge."""
        bo = self.bo_val(run)
        ext = [_ext_val(nm, pi, self.prev, eng) for nm in self.a["ext"]]
        lane = []
        for k in range(self.K):
            src = ext + [self.q[j] for j in self.a["lane_src"][k]]
            s = self.lsel[k]
            lane.append(src[s] if s < len(src) else 0)
        l = [None] * self.N
        for i in self.order:
            ins = []
            for p in range(4):
                e = self.a["cells"][i]["pins"][p][self.sel[i][p]]
                if e[0] == "l":
                    ins.append(l[e[1]])
                elif e[0] == "q":
                    ins.append(self.q[e[1]])
                elif e[0] == "lane":
                    ins.append(lane[e[1]])
                else:
                    ins.append(0)
            idx = ins[0] | (ins[1] << 1) | (ins[2] << 2) | (ins[3] << 3)
            l[i] = (self.tt[i] >> idx) & 1
        if soft_rst:
            self.q = [0] * self.N
            self.prev = [0] * self.a["nedge"]
        else:
            self.prev = list(pi[: self.a["nedge"]])
            if run:
                self.q = l
        return bo


def verify_equiv(arch, n, pinmap, wmap, bomap, cycles=600, seed=7):
    sim = BxSimModel(arch, wmap)
    rng = random.Random(seed)
    ffq = {f["q"]: (1 if f["rst1"] else 0) for f in n.ffs}
    pi = [0] * 14
    eng = [0] * 30
    prev_pi = [0] * arch["nedge"]
    lut_by_out = {lu["out"]: lu for lu in n.luts}
    inbits = {n.ports_in[p]: e for p, e in pinmap["in"].items()}
    mism = 0
    for _ in range(cycles):
        for _ in range(rng.choice([0, 1, 2])):
            pi[rng.randrange(14)] ^= 1
        for _ in range(rng.choice([0, 1, 2, 3])):
            eng[rng.randrange(30)] ^= 1
        val = {}

        def ev(b):
            if b == "0":
                return 0
            if b == "1":
                return 1
            if b in val:
                return val[b]
            if b in inbits:
                ename = inbits[b]
                if ename in ("const0", "const1"):
                    v = int(ename[-1])
                else:
                    v = _ext_val(ename, pi, prev_pi, eng)
            elif b in ffq:
                v = ffq[b]
            elif b in lut_by_out:
                lu = lut_by_out[b]
                idx = 0
                for pos, bb in enumerate(lu["ins"]):
                    idx |= ev(bb) << pos
                v = lu["tt"][idx]
            else:
                v = 0
            val[b] = v
            return v

        bo_byte = sim.step(pi, eng, run=1, soft_rst=0)
        for port, bo_idx in bomap.items():
            exp = ev(n.ports_out[port])
            got = (bo_byte >> bo_idx) & 1
            if got != exp:
                mism += 1
        ffq = {f["q"]: ev(f["d"]) for f in n.ffs}
        prev_pi = list(pi[: arch["nedge"]])
    if mism:
        raise MapError("equivalence check failed (%d mismatches over %d cycles)" % (mism, cycles))


def parse_pins(path):
    pm = {"in": {}, "out": {}}
    with open(path) as fh:
        for ln in fh:
            ln = ln.split("#")[0].strip()
            if not ln:
                continue
            t = ln.split()
            if t[0] == "in":
                pm["in"][t[1]] = t[2]
            elif t[0] == "out":
                if t[2] == "any":
                    pm["out"][t[1]] = None
                elif t[2].startswith("bo"):
                    pm["out"][t[1]] = int(t[2][2:])
                else:
                    raise MapError("output %s must be bound to bo0..bo7 or any" % t[1])
            else:
                raise MapError("bad pin map line: %s" % ln)
    return pm


def compile_verilog(
    files,
    top,
    pinmap,
    arch_path,
    peer_sel=0,
    full_image=True,
    seed=1,
    tries=12,
    iters=20000,
    verify_cycles=600,
    outdir=None,
):
    """Compile Verilog module `top` onto `arch_path`, verify equivalence, and return bx_block word map."""
    with open(arch_path) as fh:
        arch = json.load(fh)
    pm_in = dict(pinmap.get("in", {}))
    pm_out = {}
    for port, bo in pinmap.get("out", {}).items():
        if isinstance(bo, str):
            pm_out[port] = None if bo == "any" else int(bo.replace("bo", ""))
        else:
            pm_out[port] = bo
    for ename in pm_in.values():
        if ename not in arch["ext"] and ename not in ("const0", "const1"):
            raise MapError("external net %s is not in arch.json ext list (K=%d)" % (ename, arch["K"]))
    for bo in pm_out.values():
        if bo is not None and not 0 <= bo < arch["nout"]:
            raise MapError("bo%d out of range" % bo)

    ws_base = _pick_staging_parent(outdir)
    with tempfile.TemporaryDirectory(dir=ws_base, prefix=".bxwork_") as tmp_out:
        work = outdir if outdir is not None else tmp_out
        js = run_yosys(files, top, work)
        n = load_netlist(js, top)
        cells, outs = pack(n, {"in": pm_in, "out": pm_out})
        cells, cid_remap = collapse_luts(cells)
        outs = {port: (cid_remap[cid], bo) for port, (cid, bo) in outs.items()}
        comb_levels(cells, arch["D"])
        if len(cells) > arch["N"]:
            raise MapError("needs %d cells, block has %d" % (len(cells), arch["N"]))
        try:
            pl, lane_of, sel, _ = solve(arch, cells, outs, seed, tries, iters)
        except MapError as e0:
            pl = None
            for R in (3, 2):
                cells2, made = replicate(cells, R)
                if made == 0 or len(cells2) > arch["N"]:
                    continue
                comb_levels(cells2, arch["D"])
                try:
                    pl, lane_of, sel, _ = solve(arch, cells2, outs, seed, tries, iters)
                    cells = cells2
                    break
                except MapError:
                    pl = None
            if pl is None:
                raise e0
        wmap, bomap = make_config(arch, cells, pl, lane_of, sel, outs, peer_sel=peer_sel, full_image=full_image)
        if verify_cycles > 0:
            verify_equiv(arch, n, {"in": pm_in, "out": pm_out}, wmap, bomap, cycles=verify_cycles)
        if outdir is not None:
            with open(os.path.join(outdir, "config.bcfg"), "w") as fh:
                for addr in sorted(wmap):
                    fh.write("%04X%08X\n" % (addr, wmap[addr]))
            with open(os.path.join(outdir, "map.json"), "w") as fh:
                json.dump({"bomap": bomap, "peer_sel": peer_sel}, fh)
        return wmap


def main(argv=None):
    ap = argparse.ArgumentParser(description="Compile Verilog onto GPIHost bx_block")
    ap.add_argument("--arch", required=True)
    ap.add_argument("--top", required=True)
    ap.add_argument("--pins", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--peer", default="0")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--sparse", action="store_true")
    ap.add_argument("files", nargs="+")
    args = ap.parse_args(argv)
    if os.path.exists(args.out):
        sys.stderr.write("bxmap: %s already exists\n" % args.out)
        return 2
    os.makedirs(args.out)
    pm = parse_pins(args.pins)
    compile_verilog(
        args.files,
        args.top,
        pm,
        args.arch,
        peer_sel=int(args.peer, 0),
        full_image=not args.sparse,
        seed=args.seed,
        outdir=args.out,
    )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except MapError as exc:
        sys.stderr.write("bxmap: DOES NOT FIT: %s\n" % exc)
        sys.exit(1)
    except OSError as exc:
        sys.stderr.write("bxmap: %s\n" % exc)
        sys.exit(1)
