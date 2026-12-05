#!/usr/bin/env python3
"""bxarch.py: the architecture of the BX block (LUT4 cells with programmable routing), as data.

One function, build(), returns a dict (the "arch"). gen_bx_block.py turns it into Verilog; the test model
(tb/bx_model.py) and the LUT mapper (tools/gpihost/bxmap.py) read the same dict from arch.json. Nothing here knows Verilog.

THE ROUTING RULE (what makes the block acyclic and bounds the logic depth)
  * N = D * M cells in D levels of M columns. Cell i = lvl * M + col.
  * Every cell is a LUT4 followed by a flip-flop (D = LUT output). It offers TWO nets: l_i (the LUT output, combinational)
    and q_i (the flip-flop output, registered).
  * A cell may read the combinational net l_j of another cell ONLY IF level(j) < level(i). So every combinational path
    inside the block has at most D LUT levels, and there is no combinational loop whatever the configuration.
  * Everything else a cell reads is registered: q of any cell, a lane, an external net. Feedback is only through flip-flops.
  * Each of the 4 LUT inputs picks one of 2**SW nets (default SW = 4: a 16:1 selector; SW = 3 was measured too and maps far
    fewer designs). Per input: LOC local entries (nets of cells within two columns to the left or right) and LP lane entries.
    A lane is a shared wire driven by a selectable source (any external net, or the q of one of N/K cells). With lanedup = 2
    every lane is seen by two of the four inputs (lane_vis).
  * External nets are only reachable through lanes (K lanes), so a design can use at most K distinct external or far nets.
  * Lane k selects one of 2**lane_w sources: the E external nets (select 0..E-1), then F = 2**lane_w - E cell feedbacks
    (select E..E+F-1, the q of lane_src[k][0..F-1]). Output o (8 of them) is the q of one of the cells whose class
    (col * D + lvl) mod 8 is o. Any window of two adjacent columns holds one cell of every output class.

CHANGES AGAINST THE FIRST VERSION OF THIS ARCHITECTURE (the base):
  * External nets: K = 16 lanes: 60 nets (pi[13:0], rise and fall of pi[7:0], 3 engines x 10 nets); K = 8 lanes: 28 nets
    (pi[7:0], rise and fall of pi[3:0], 3 engines x 4 key nets {flag0, match2_q, tx_pull_q, rx_push_q}; these 4 were chosen as
    the most useful). See ext_names().
  * Lane feedbacks: every lane offers F = 2**lane_w - E cell q (F = 4 for both K = 16 and K = 8), not only the cells of its own
    class. Lane k slot s takes the cell of class (t + t // N) mod N, t = s * K + k (slot 0 is the base's rule, class k mod N).
  * Lane visibility: lane k is seen by pins (k + r) mod 4, r = 0 .. lanedup - 1 (for lanedup = 2 and 4 the same sets as the
    base; for lanedup = 1 interleaved, k mod 4 = p, where the base used blocks of K/4 lanes). On pin p the lanes are listed from
    lane p upward (mod K), so entry LOC (the first lane entry) of pin p is always lane p. The base listed them in ascending lane
    order (pin 1, entry 8 = lane 0). Only the order of the entries changed, so the block maps exactly the same designs.
"""
import json
import math

# The engine's 10 registered nets, bit 0 first: eng[10*e + b] is ENG_NAMES[b] of engine e.
ENG_NAMES = ["pout0", "pout1", "pout2", "pout3", "flag0", "tx_empty", "rx_avail", "match2_q", "tx_pull_q", "rx_push_q"]
ENG_KEY_BITS = [4, 7, 8, 9]    # K = 8: flag0, match2_q, tx_pull_q, rx_push_q
NENGINES = 3


def ext_names(K):
    """External nets of a block with K lanes, in lane-select order (select value = list index)."""
    if K >= 16:
        npin, nedge, ebits = 14, 8, list(range(10))
    else:
        npin, nedge, ebits = 8, 4, list(ENG_KEY_BITS)
    names = ["pi%d" % i for i in range(npin)]
    names += ["pi%d_rise" % i for i in range(nedge)]
    names += ["pi%d_fall" % i for i in range(nedge)]
    for e in range(NENGINES):
        names += ["e%d_%s" % (e, ENG_NAMES[b]) for b in ebits]
    return names, npin, nedge, ebits


def clog2(x):
    return max(1, math.ceil(math.log2(x)))


def local_candidates(D, M, lvl, col):
    """Ordered list of the nets a cell at (lvl, col) can see locally, most useful first. Entries are ('l', j) or ('q', j).
    Used round-robin over the 4 pins, so neighbours in this list sit on different pins."""
    def idx(l, c):
        if 0 <= l < D and 0 <= c < M:
            return l * M + c
        return None
    out = []

    def add(kind, l, c):
        j = idx(l, c)
        if j is None:
            return
        if kind == "l" and not (l < lvl):
            return
        e = (kind, j)
        if e not in out:
            out.append(e)

    add("q", lvl, col)                       # own state
    add("l", lvl - 1, col)                   # comb from the level below, same column
    add("q", lvl, col - 1)
    add("q", lvl, col + 1)
    add("l", lvl - 1, col - 1)
    add("l", lvl - 1, col + 1)
    others = []
    for d in range(1, D):                    # other levels of the same column, nearest first
        for s in (-1, 1):
            if 0 <= lvl + s * d < D:
                others.append(lvl + s * d)
    for l in others:
        add("q", l, col)
    for d in range(2, D):
        add("l", lvl - d, col)
    for l in others:
        add("q", l, col - 1)
        add("q", l, col + 1)
    for d in range(2, D):
        add("l", lvl - d, col - 1)
        add("l", lvl - d, col + 1)
    add("q", lvl, col - 2)
    add("q", lvl, col + 2)
    for l in others:
        add("q", l, col - 2)
        add("q", l, col + 2)
    return out


def build(D=4, M=16, K=16, SW=4, ldup=1, lanedup=2):
    """ldup: on how many of the 4 pins each local net appears; lanedup: on how many pins each lane appears."""
    N = D * M
    ext, npin, nedge, ebits = ext_names(K)
    E = len(ext)
    NSEL = 1 << SW
    LOC = NSEL // 2
    LP = NSEL - LOC
    assert K % 4 == 0, "lanes must be a multiple of 4"
    assert lanedup in (1, 2, 4), "lanedup must be 1, 2 or 4"
    assert 4 * LP == K * lanedup, "lane slots per cell (4 * %d) must equal lanes * lanedup (%d * %d)" % (LP, K, lanedup)
    # lane visibility: lane k is seen by pins (k + r) mod 4, r = 0 .. lanedup - 1; pin p lists its lanes from lane p upward (mod K)
    lane_vis = [[] for _ in range(4)]
    for p in range(4):
        for o in range(K):
            k = (p + o) % K
            if (p - k) % 4 < lanedup:
                lane_vis[p].append(k)
    assert all(len(v) == LP for v in lane_vis), lane_vis
    cells = []
    for i in range(N):
        lvl, col = divmod(i, M)
        cand = local_candidates(D, M, lvl, col)[: 4 * LOC // ldup]
        pins = [[] for _ in range(4)]
        fill = [0, 0, 0, 0]
        # comb nets (l) and registered nets (q) are dealt to the pins in separate rotations, so that two comb nets (or two
        # registered nets) of one neighbourhood sit on different pins; ldup > 1 puts a net on ldup consecutive pins
        rot = {"l": 1, "q": 0, "zero": 0}
        for n in range(4 * LOC // ldup):
            net = ["zero"]
            if n < len(cand):
                net = [cand[n][0], cand[n][1]]
            kind = net[0]
            p0 = rot[kind]
            for r in range(ldup):
                p = (p0 + r) % 4
                tries = 0
                while fill[p] >= LOC and tries < 4:
                    p = (p + 1) % 4
                    tries += 1
                pins[p].append(net)
                fill[p] += 1
            rot[kind] = (p0 + ldup) % 4
        for p in range(4):
            assert len(pins[p]) == LOC, (len(pins[p]), LOC)
            for k in lane_vis[p]:
                pins[p].append(["lane", k])
        cells.append({"lvl": lvl, "col": col, "pins": pins})
    # lane and output sources: class(j) = col * D + lvl is a permutation of 0 .. N-1
    cls = [(cells[j]["col"] * D + cells[j]["lvl"]) for j in range(N)]
    cell_of_class = [0] * N
    for j in range(N):
        cell_of_class[cls[j]] = j
    lane_w = clog2(E + 1)
    F = min((1 << lane_w) - E, N)
    lane_src = [[] for _ in range(K)]
    for s in range(F):
        for k in range(K):
            t = s * K + k
            lane_src[k].append(cell_of_class[(t + t // N) % N])
    nout = 8
    out_of = [cls[j] % nout for j in range(N)]
    out_src = [[j for j in range(N) if out_of[j] == o] for o in range(nout)]
    arch = {
        "D": D, "M": M, "N": N, "K": K, "SW": SW, "NSEL": NSEL, "LOC": LOC, "LP": LP, "ldup": ldup, "lanedup": lanedup,
        "E": E, "ext": ext, "npin": npin, "nedge": nedge, "eng_bits": ebits, "neng": len(ebits), "nengines": NENGINES,
        "nout": nout, "nfb": F,
        "lane_vis": lane_vis, "lane_src": lane_src, "lane_w": lane_w,
        "out_src": out_src, "out_of": out_of, "out_w": clog2(N // nout),
        "cell_w": 16 + 4 * SW,
        "addr": {"cell": 0, "lane": 0x100, "out": 0x120, "peer": 0x130},
        "peer_w": 6,
        "cells": cells,
    }
    return arch


def check(arch):
    """Structural checks of the arch itself: acyclic by level, every net reference valid. Returns a list of problems."""
    bad = []
    N = arch["N"]
    M = arch["M"]
    for i, c in enumerate(arch["cells"]):
        if c["lvl"] * M + c["col"] != i:
            bad.append("cell %d index" % i)
        if len(c["pins"]) != 4:
            bad.append("cell %d pins" % i)
        for p, ents in enumerate(c["pins"]):
            if len(ents) != arch["NSEL"]:
                bad.append("cell %d pin %d entries %d" % (i, p, len(ents)))
            for e in ents:
                if e[0] == "l":
                    if not (0 <= e[1] < N) or arch["cells"][e[1]]["lvl"] >= c["lvl"]:
                        bad.append("cell %d pin %d reads comb of cell %s at level >= own" % (i, p, e[1]))
                elif e[0] == "q":
                    if not (0 <= e[1] < N):
                        bad.append("cell %d pin %d q index" % (i, p))
                elif e[0] == "lane":
                    if not (0 <= e[1] < arch["K"]):
                        bad.append("cell %d pin %d lane" % (i, p))
                elif e[0] != "zero":
                    bad.append("cell %d pin %d kind %s" % (i, p, e[0]))
    if arch["E"] + arch["nfb"] > (1 << arch["lane_w"]):
        bad.append("lane select too narrow")
    for k, srcs in enumerate(arch["lane_src"]):
        if len(srcs) != arch["nfb"] or len(set(srcs)) != len(srcs) or not all(0 <= j < N for j in srcs):
            bad.append("lane %d feedback sources %s" % (k, srcs))
    for p, v in enumerate(arch["lane_vis"]):
        if len(v) != arch["LP"] or len(set(v)) != len(v) or v[0] != p % arch["K"]:
            bad.append("pin %d lane visibility %s" % (p, v))
    return bad


if __name__ == "__main__":
    import sys
    a = build()
    probs = check(a)
    print("N=%d E=%d lane_w=%d out_w=%d cell_w=%d problems=%d" % (a["N"], a["E"], a["lane_w"], a["out_w"], a["cell_w"], len(probs)))
    for p in probs[:10]:
        print(p)
    sys.exit(1 if probs else 0)
