#!/usr/bin/env python3
"""bx_model.py: independent reference model of the generated bx_block and vector generator.

Written from the block's specification and the routing TABLE in arch.json (not from bx_block.v or the generator's emit()).
Usage: python3 -I bx_model.py <arch.json> <out.hex> [--seed N] [--epochs N] [--run N]
"""
import argparse
import json
import random

SPEC_ENG = ["pout0", "pout1", "pout2", "pout3", "flag0", "tx_empty", "rx_avail", "match2_q", "tx_pull_q", "rx_push_q"]


def ext_value(name, pi, prev, eng):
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


class Model:
    def __init__(self, a):
        self.a = a
        self.N, self.K = a["N"], a["K"]
        self.tt = [0] * self.N
        self.sel = [[0] * 4 for _ in range(self.N)]
        self.lsel = [0] * self.K
        self.osel = [0] * 8
        self.peer = 0
        self.q = [0] * self.N
        self.prev = [0] * a["nedge"]
        self.order = sorted(range(self.N), key=lambda i: a["cells"][i]["lvl"])

    def comb(self, pi, eng):
        a = self.a
        ext = [ext_value(n, pi, self.prev, eng) for n in a["ext"]]
        lane = []
        for k in range(self.K):
            src = ext + [self.q[j] for j in a["lane_src"][k]]
            s = self.lsel[k]
            lane.append(src[s] if s < len(src) else 0)
        l = [None] * self.N
        for i in self.order:
            ins = []
            for p in range(4):
                e = a["cells"][i]["pins"][p][self.sel[i][p]]
                if e[0] == "l":
                    assert l[e[1]] is not None, "comb net of a cell not yet computed"
                    ins.append(l[e[1]])
                elif e[0] == "q":
                    ins.append(self.q[e[1]])
                elif e[0] == "lane":
                    ins.append(lane[e[1]])
                else:
                    ins.append(0)
            idx = ins[0] | (ins[1] << 1) | (ins[2] << 2) | (ins[3] << 3)
            l[i] = (self.tt[i] >> idx) & 1
        return l

    def bo(self, run):
        v = 0
        for o in range(8):
            srcs = self.a["out_src"][o]
            s = self.osel[o]
            b = self.q[srcs[s]] if s < len(srcs) else 0
            v |= (b & run) << o
        return v

    def write(self, addr, data):
        a = self.a
        SW, LW, OW = a["SW"], a["lane_w"], a["out_w"]
        if addr < self.N:
            self.tt[addr] = data & 0xFFFF
            for p in range(4):
                self.sel[addr][p] = (data >> (16 + SW * p)) & ((1 << SW) - 1)
        elif 0x100 <= addr < 0x100 + self.K:
            self.lsel[addr - 0x100] = data & ((1 << LW) - 1)
        elif 0x120 <= addr < 0x128:
            self.osel[addr - 0x120] = data & ((1 << OW) - 1)
        elif addr == 0x130:
            self.peer = data & 0x3F


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("arch")
    ap.add_argument("out")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--epochs", type=int, default=150)
    ap.add_argument("--run", type=int, default=40)
    args = ap.parse_args()
    with open(args.arch) as fh:
        a = json.load(fh)
    rng = random.Random(args.seed)
    m = Model(a)
    lines = []

    def clock(we, addr, data, run, srst, pi, eng, check):
        if we and run:
            raise SystemExit("write while running")
        exp_bo = m.bo(run)
        exp_peer = m.peer
        l = m.comb(pi, eng)
        if srst:
            m.q = [0] * m.N
            m.prev = [0] * a["nedge"]
        else:
            m.prev = pi[: a["nedge"]]
            if run:
                m.q = l
        if we:
            m.write(addr, data)
        piv = sum(b << i for i, b in enumerate(pi))
        engv = sum(b << i for i, b in enumerate(eng))
        w = (we & 1) | (addr << 1) | (data << 11) | (run << 43) | (srst << 44) | (piv << 45) | (engv << 59) \
            | (exp_bo << 89) | (exp_peer << 97) | (check << 103)
        lines.append("%032x" % w)

    pi = [0] * 14
    eng = [0] * 30
    for _ in range(4):
        clock(0, 0, 0, 0, 0, pi, eng, 1)
    for ep in range(args.epochs):
        writes = []
        for i in range(m.N):
            writes.append((i, rng.getrandbits(32)))
        for k in range(m.K):
            if rng.randrange(4) == 0:
                s = (1 << a["lane_w"]) - 1 - rng.randrange(a["nfb"])
            else:
                s = rng.randrange(a["E"])
            writes.append((0x100 + k, s))
        for o in range(8):
            writes.append((0x120 + o, rng.getrandbits(a["out_w"])))
        writes.append((0x130, rng.getrandbits(32)))
        rng.shuffle(writes)
        for (ad, d) in writes:
            clock(1, ad, d, 0, 0, pi, eng, 1)
        clock(0, 0, 0, 0, 0, pi, eng, 1)
        if rng.randrange(3) == 0:
            clock(0, 0, 0, 0, 1, pi, eng, 1)
        for _ in range(args.run):
            pi = [b ^ (1 if rng.randrange(3) == 0 else 0) for b in pi]
            eng = [b ^ (1 if rng.randrange(4) == 0 else 0) for b in eng]
            clock(0, 0, 0, 1, 0, pi, eng, 1)
        clock(0, 0, 0, 0, 0, pi, eng, 1)
    with open(args.out, "w") as f:
        f.write("\n".join(lines) + "\n")
    print("wrote %d vectors to %s" % (len(lines), args.out))


if __name__ == "__main__":
    main()
