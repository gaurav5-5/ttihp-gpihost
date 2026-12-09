"""scenario.py: what one protocol scenario is (programs, pin map, stimulus, checks) and how it becomes host frames.

Pad names: P0..P7 = uio[7:0] (bidirectional), P8..P13 = ui_in[5:0] (inputs), U0..U5 = uo_out[5:0] (outputs).
Engine input pool: P0..P13 = 0..13, "0" = 14, "1" = 15, BO0..BO7 = 16..23.
Output sources: "E<e>.<i>" = engine e signal i = 4e + i, BO0..BO7 = 12..19, "0" = 20, "1" = 21.
uio oe modes: off 0, on 1, eng 2 (the selected engine signal's poe), bo 3 (bo[4 + (p & 3)]).
Time: cycle k spans [k T, (k + 1) T); its rising edge (edge k) is at (k + 1) T. The external driver level of cycle k is
the stimulus waveform at k T + T / 2. Clock 0 is the first cycle in which the run bit is 1 at the engines.
"""
import os
from dataclasses import dataclass, field
from fractions import Fraction
from typing import Callable, Dict, List, Optional

from . import paths

paths.setup_imports()
from gpihost import gpasm, bxmap, gpmodel  # noqa: E402

UIO_PADS = ["P%d" % i for i in range(8)]
UI_PADS = ["P%d" % i for i in range(8, 14)]
UO_PADS = ["U%d" % i for i in range(6)]
OE_MODE = {"off": 0, "on": 1, "eng": 2, "bo": 3}


def pool_index(src):
    if src == "0":
        return 14
    if src == "1":
        return 15
    if src.startswith("BO"):
        return 16 + int(src[2:])
    if src.startswith("P"):
        return int(src[1:])
    raise ValueError("unknown engine input source %r" % (src,))


def src_index(src):
    if src == "0":
        return 20
    if src == "1":
        return 21
    if src.startswith("BO"):
        return 12 + int(src[2:])
    if src.startswith("E"):
        e, i = src[1:].split(".")
        return 4 * int(e) + int(i)
    raise ValueError("unknown output source %r" % (src,))


@dataclass
class Scenario:
    name: str
    title: str
    clk_ns: Fraction
    nclk: int
    engines: Dict[int, str]                       # engine -> .pdl file (relative to this suite)
    in_sel: Dict[int, List[str]]                  # engine -> 4 pool sources
    uio: Dict[str, dict] = field(default_factory=dict)   # "P3" -> {"src": "E0.3", "oe": "eng", "od": False}
    uo: Dict[str, str] = field(default_factory=dict)     # "U0" -> "E0.1"
    bx: Optional[dict] = None                     # {"files": [...], "top": .., "pinmap": {..}, "peer_sel": 0}
    filt_bypass: int = 0x3FFF
    pipe_cfg: int = 0
    tx_init: Dict[int, List[int]] = field(default_factory=dict)
    wired: List[str] = field(default_factory=list)        # uio pads that are wired-AND buses with a pull-up
    idle: Dict[str, int] = field(default_factory=dict)    # external idle level per pad (default: uio 1, ui 0)
    ext: Dict[str, list] = field(default_factory=dict)    # external driver waveform per pad: [(t_ns, level), ...]
    drain: int = 0                                # host RX drain period in clocks (0: read at the end)
    checks: Optional[Callable] = None             # checks(waves) -> [(name, ok, detail)]
    spec: str = ""                                # which protocol behaviour and chip features the scenario covers
    readme: str = ""
    variant: str = "K16"                          # bx_block arch used for the bx image
    run_mask: Optional[int] = None
    notes: List[str] = field(default_factory=list)
    fifo_content: bool = True                     # False: the RX words are markers, only their count is checked

    # ---- program images ----
    def engine_maps(self):
        if 1 in self.engines:
            raise ValueError("scenario %s gives a program to E1: the chip and the RTL harness have no E1" % self.name)
        maps = {}
        for e, fn in sorted(self.engines.items()):
            path = os.path.join(paths.HERE, fn)
            with open(path) as fh:
                maps[e] = gpasm.assemble(fh.read(), engine_id=e, base_dir=os.path.dirname(path))
        return maps

    def bx_map(self):
        if self.bx is None:
            return None
        files = [os.path.join(paths.HERE, f) for f in self.bx["files"]]
        return bxmap.compile_verilog(files, self.bx["top"], self.bx["pinmap"], paths.ARCH[self.variant],
                                     peer_sel=self.bx.get("peer_sel", 0))

    def pinmat_words(self):
        pm = {}
        for e in range(3):
            sel = self.in_sel.get(e, ["0", "0", "0", "0"])
            w = 0
            for i, src in enumerate(sel):
                w |= pool_index(src) << (5 * i)
            pm[0xE00 + e] = w
        for pad, d in self.uio.items():
            p = int(pad[1:])
            if not 0 <= p <= 7:
                raise ValueError("uio pad %s" % pad)
            w = src_index(d["src"]) | (OE_MODE[d.get("oe", "on")] << 5) | ((1 if d.get("od", False) else 0) << 7)
            pm[0xE10 + p] = w
        for pad, src in self.uo.items():
            q = int(pad[1:])
            pm[0xE18 + q] = src_index(src) | (1 << 6)
        return pm

    def frames(self):
        """Host frames in order; the last frame is the run REG_WRITE 0x03 (clock 0 follows it)."""
        maps = self.engine_maps()
        fr = gpmodel.pack_bitstream(e0=maps.get(0), e1=maps.get(1), e2=maps.get(2), bx=self.bx_map(),
                                    pinmat=self.pinmat_words(), filt_bypass=self.filt_bypass,
                                    pipe_cfg=self.pipe_cfg, tx_init=self.tx_init or None, run_mask=self.run_mask)
        if not (fr and fr[-1][0] == 0x01 and fr[-1][1] == 0x03):
            raise ValueError("pack_bitstream did not end with the run REG_WRITE 0x03")
        return fr

    # ---- stimulus ----
    def wired_mask(self):
        m = 0
        for pad in self.wired:
            m |= 1 << int(pad[1:])
        return m

    def idle_level(self, pad):
        if pad in self.idle:
            return self.idle[pad]
        return 1 if pad in UIO_PADS else 0

    def stimulus(self):
        """Per-clock external drivers: (ext_uio[k], ext_ui[k]) for k = 0 .. nclk - 1."""
        import math
        T = Fraction(self.clk_ns)
        nclk = self.nclk
        ext_uio = [0] * nclk
        ext_ui = [0] * nclk
        for pads, acc in ((UIO_PADS, ext_uio), (UI_PADS, ext_ui)):
            for i, pad in enumerate(pads):
                cur = self.idle_level(pad) & 1
                lvl = [cur] * nclk
                pos = 0
                for t_ev, v in sorted(self.ext.get(pad, []), key=lambda x: x[0]):
                    # the event is seen from the first cycle k with k T + T / 2 >= t_ev
                    k0 = math.ceil((Fraction(t_ev) - T / 2) / T)
                    k0 = min(max(k0, 0), nclk)
                    if k0 > pos:
                        lvl[pos:k0] = [cur] * (k0 - pos)
                        pos = k0
                    cur = v & 1
                lvl[pos:] = [cur] * (nclk - pos)
                bit = 1 << i
                for k in range(nclk):
                    if lvl[k]:
                        acc[k] |= bit
        return ext_uio, ext_ui
