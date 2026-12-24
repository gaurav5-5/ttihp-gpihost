#!/usr/bin/env python3
"""make_path_traces.py: write the path traces of the chip top test (test/paths_*.trace) with the toolchain in tools/gpihost.

Usage: make_path_traces.py <out directory> [<arch.json>]   (default arch: tools/gpihost/arch/N16_K16.json)
Writes one file per scenario, test/paths_<name>.trace. test/test_paths.py plays each file on the pins of the chip and
checks every value the file states; the format is described in test/hostlib.py.

Every expected value comes from the cycle model tools/gpihost/gpmodel.py (GPIHostOracle, one SRAM engine, as the
chip is built), never from the RTL. The model applies a frame in zero time and the chip needs hundreds of clocks, so
a value is written to a trace only when the model has reached a steady state: the generator steps a copy of the model
for SETTLE more clocks and refuses a value that changes. Then the chip, which is never earlier than the model, shows
the same value whatever its frame timing.

A scenario is a list of steps on a Scenario object (part 2); the scenarios are in part 4. Each scenario is written for
what it makes visible at the pins (the comment at its head says what). The LUT fabric designs and the engine programs
they use are in part 3.
"""
import copy
import os
import sys
import tempfile

TOOLS = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, TOOLS)
from gpihost import gpasm, bxmap, gpmodel

SETTLE = 400  # clocks a value must keep after the model has reached it
BO_BASE = 12  # pin matrix output select of bo0 (bo0..bo7 are 12..19)


# ---------------------------------------------------------------- part 1: frames of configuration words
def word_frames(first_word, words):
    """Block-load frames that write words ({offset: value}) at word address first_word + offset."""
    absolute = {first_word + a: v for a, v in words.items()}
    return [gpmodel.block_load_frame(w * 4, payload) for w, payload in gpmodel._contiguous_word_runs(absolute)]


def engine_frames(engine, words):
    """Frames for the word map of an engine program. E0 and E2 only (E1 is not built)."""
    base = {0: 0x000, 2: 0x800}[engine]
    return word_frames(base, words)


def pinmat_frames(in_sel=None, uio=None, uo=None):
    """Frames for the pin matrix words. in_sel: {engine: 20-bit word}; uio: {pad: word}; uo: {pad: word}."""
    words = {}
    for e, w in (in_sel or {}).items():
        words[0xE00 + e] = w
    for p, w in (uio or {}).items():
        words[0xE10 + p] = w
    for p, w in (uo or {}).items():
        words[0xE18 + p] = w
    return word_frames(0, words)


def tx_push_frames(engine, values):
    return [gpmodel.block_load_frame((0xE30 + engine) * 4, v.to_bytes(4, "little")) for v in values]


def bx_frames(words):
    return word_frames(0xC00, words)


def uio_word(sel, mode, od=0):
    """Pin matrix word of a bidirectional pad: output select, output enable mode (0 off, 1 on, 2 engine, 3 bo), open drain."""
    return (od << 7) | (mode << 5) | sel


def uo_word(sel, en):
    """Pin matrix word of an output-only pad: output select and enable."""
    return (en << 6) | sel


def run(mask):
    return gpmodel.reg_write_frame(0x03, mask)


def irq_mask(mask):
    return gpmodel.reg_write_frame(0x02, mask)


def rx_pop(mask):
    return gpmodel.reg_write_frame(0x05, mask)


def soft_reset(mask):
    return gpmodel.reg_write_frame(0x04, mask)


# ---------------------------------------------------------------- part 2: one scenario, played on the model while the trace is written
class Scenario:
    def __init__(self, arch):
        self.arch = arch
        self.lines = []
        self.ui = 0
        self.uio = 0
        self.o = None

    def new_model(self):
        return gpmodel.GPIHostOracle(arch_path=self.arch, fd=4, fast_pad=1, n_sram=1)

    def note(self, text):
        self.lines.append("# " + text)

    def reset(self):
        """Hard reset of the chip. The pins are 0 afterwards."""
        self.lines.append("reset")
        self.o = self.new_model()
        self.ui = 0
        self.uio = 0

    def frame(self, fr):
        resp = self.o.apply_host_frame(fr)
        if resp != bytes([gpmodel.RESP_OK]):
            raise ValueError("the model does not answer 0xA5 to frame %s: %s" % (bytes(fr).hex(), resp.hex()))
        self.lines.append("%d %s" % (len(fr), " ".join("%02x" % b for b in fr)))

    def frames(self, frs):
        for fr in frs:
            self.frame(fr)

    def wait(self, clocks):
        for _ in range(clocks):
            self.o.step(ui_in6=self.ui, uio_in=self.uio)
        self.lines.append("wait %d" % clocks)

    def pins(self, ui6, uio):
        self.ui = ui6 & 0x3F
        self.uio = uio & 0xFF
        self.lines.append("pins %02x %02x" % (self.ui, self.uio))

    def _settled(self, what, fn):
        """fn(model) must give the same value now and after SETTLE more clocks (checked at every clock)."""
        value = fn(self.o)
        probe = copy.deepcopy(self.o)
        for k in range(SETTLE):
            probe.step(ui_in6=self.ui, uio_in=self.uio)
            if fn(probe) != value:
                raise ValueError("%s is not steady in the model: it changes %d clocks after the step before it" % (what, k + 1))
        return value

    def rd(self, addr):
        fr = gpmodel.reg_read_frame(addr)

        def fn(model):
            return model.apply_host_frame(fr)[0]

        value = self._settled("REG_READ 0x%02x" % addr, fn)
        self.lines.append("rd %02x %02x" % (addr, value))
        return value

    def poll(self, addr, mask, value):
        """A register field that changes all the time: the chip must show value within 8 reads. The model must show it in
        at least half of the next SETTLE clocks."""
        fr = gpmodel.reg_read_frame(addr)
        probe = copy.deepcopy(self.o)
        hits = 0
        for _ in range(SETTLE):
            probe.step(ui_in6=self.ui, uio_in=self.uio)
            if (probe.apply_host_frame(fr)[0] & mask) == value:
                hits += 1
        if 2 * hits < SETTLE:
            raise ValueError("REG_READ 0x%02x shows %02x under mask %02x in %d of %d clocks only" % (addr, value, mask, hits, SETTLE))
        self.lines.append("poll %02x %02x %02x" % (addr, mask, value))

    def blk(self, word, nbytes):
        """BLOCK_READ of nbytes from word address `word` (4 bytes per word)."""
        fr = gpmodel.block_read_frame(word * 4, nbytes)

        def fn(model):
            return model.apply_host_frame(fr)[:nbytes]

        value = self._settled("BLOCK_READ 0x%03x" % word, fn)
        self.lines.append("blk %04x %d %s" % (word * 4, nbytes, " ".join("%02x" % b for b in value)))
        return value

    def chk(self):
        """All three output ports, as the model has them now."""
        def fn(model):
            return (model.uo_out6, model.uio_out, model.uio_oe)

        uo, out, oe = self._settled("the output pins", fn)
        self.lines.append("chk %02x %02x %02x" % (uo, out, oe))
        return uo, out, oe

    def irq(self):
        """The level of HOST_IRQ while the host link is idle: any attention source that the mask lets through."""
        def fn(model):
            rx_ne = sum((1 if model.rx_fifos[e] else 0) << e for e in range(3))
            tx_empty = sum((0 if model.tx_fifos[e] else 1) << e for e in range(3))
            ovf = int(any(model.tx_ovf) or any(model.rx_ovf))
            if model.irq_mask & 0x80:
                raise ValueError("irq() does not model the flag0 source (mask bit 7)")
            return int((model.irq_mask & ((ovf << 6) | (tx_empty << 3) | rx_ne)) != 0)

        value = self._settled("HOST_IRQ", fn)
        self.lines.append("irq %d" % value)
        return value

    def text(self):
        return "\n".join(self.lines) + "\n"


# ---------------------------------------------------------------- part 3: engine programs and LUT fabric designs
# E0 takes four samples of a constant 1 (6 clocks apart), pushes the RX word once and stays in END.
PUSH_E0_PDL = """
ctrl pre=0 msb=1
thr 4
timing T6 period=6
char SMP e0=smp
slot S0 timing=T6 rep=3 s0=SMP next=END
slot END timing=T6 rep=forever
row scope=S0 when=bitcnt goto=END do=push
"""

# E2 waits for a word in its TX FIFO, pulls it once and stays in S1.
PULL_E2_PDL = """
ctrl pre=0 msb=1
timing T1 period=1
slot S0 timing=T1 rep=forever
slot S1 timing=T1 rep=forever
row scope=S0 when=fifo goto=S1 do=pull
"""

# Sticky copies (an event pulse is one clock long) of four event nets and plain copies of four level nets.
EVENTS_V = """
module events(
    input  wire clk,
    input  wire rst_n,
    input  wire p0, input wire p1, input wire p2, input wire p3,
    input  wire l0, input wire l1, input wire l2, input wire l3,
    output reg  y0, output reg y1, output reg y2, output reg y3,
    output reg  y4, output reg y5, output reg y6, output reg y7
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            y0 <= 1'b0; y1 <= 1'b0; y2 <= 1'b0; y3 <= 1'b0;
            y4 <= 1'b0; y5 <= 1'b0; y6 <= 1'b0; y7 <= 1'b0;
        end else begin
            y0 <= y0 | p0;
            y1 <= y1 | p1;
            y2 <= y2 | p2;
            y3 <= y3 | p3;
            y4 <= l0;
            y5 <= l1;
            y6 <= l2;
            y7 <= l3;
        end
    end
endmodule
"""
EVENTS_MAP = {
    "in": {"p0": "e0_tx_pull_q", "p1": "e0_rx_push_q", "p2": "e2_tx_pull_q", "p3": "e2_rx_push_q",
           "l0": "e0_tx_empty", "l1": "e0_rx_avail", "l2": "e2_tx_empty", "l3": "e2_rx_avail"},
    "out": {"y%d" % i: i for i in range(8)},
}


def asm(text, engine):
    """Sparse word map of an engine program: only the words the program writes (the rest is zero after reset)."""
    return gpasm.assemble(text, engine_id=engine, full_image=False)


def compile_bx(verilog, top, pinmap, arch, peer_sel=0):
    """Sparse word map of a LUT fabric design, from Verilog text. Returns {offset in the block: word}."""
    with tempfile.TemporaryDirectory(dir=os.path.dirname(os.path.abspath(__file__)), prefix=".bx_") as td:
        path = os.path.join(td, top + ".v")
        with open(path, "w") as fh:
            fh.write(verilog)
        return bxmap.compile_verilog([path], top, pinmap, arch, peer_sel=peer_sel, full_image=False)


# Peer test: the engine raises flag0 once, then drives s0 high exactly while its peer input is high.
def mirror_pdl(period):
    return """
ctrl pre=0 msb=1
timing T period=%d
char LO e0=d0
char HI e0=d1
slot INIT timing=T next=S0 s0=LO
slot S0 timing=T rep=forever s0=LO
slot S1 timing=T rep=forever s0=HI
row scope=INIT when=rep_done goto=S0 do=raise
row scope=S0 when=peer goto=S1
row scope=S1 when=peer pol=0 goto=S0
""" % period


# Four registered copies of pi0..pi3 on bo0..bo3 (the peer inputs "bo" of the engines)
COPY4_V = """
module copy4(
    input  wire clk,
    input  wire rst_n,
    input  wire x0, input wire x1, input wire x2, input wire x3,
    output reg  y0, output reg y1, output reg y2, output reg y3
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            y0 <= 1'b0; y1 <= 1'b0; y2 <= 1'b0; y3 <= 1'b0;
        end else begin
            y0 <= x0; y1 <= x1; y2 <= x2; y3 <= x3;
        end
    end
endmodule
"""
COPY4_MAP = {"in": {"x%d" % i: "pi%d" % i for i in range(4)}, "out": {"y%d" % i: i for i in range(4)}}


# Reset test: the engine raises flag0, samples a constant 1 four times, pushes, and then drives s1 high for ever.
def keeper_pdl(period):
    return """
ctrl pre=0 msb=1
thr 4
timing T period=%d
char SMP e0=smp
char HI e0=d1
slot INIT timing=T next=S0
slot S0 timing=T rep=3 s0=SMP s1=HI next=END
slot END timing=T rep=forever s1=HI
row scope=INIT when=rep_done goto=S0 do=raise
row scope=S0 when=bitcnt goto=END do=push
""" % period


# y0 stays 1 once pi0 was 1; y1 and y2 stay 1 once the match2 event register of E0 or of E2 was 0 (a soft reset of
# the engine clears that register for one clock, and match2 of a blank engine is 1 all the time).
STICKY_V = """
module sticky(
    input  wire clk,
    input  wire rst_n,
    input  wire x, input wire m0, input wire m2,
    output reg  y0, output reg y1, output reg y2
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            y0 <= 1'b0; y1 <= 1'b0; y2 <= 1'b0;
        end else begin
            y0 <= y0 | x;
            y1 <= y1 | !m0;
            y2 <= y2 | !m2;
        end
    end
endmodule
"""
STICKY_MAP = {"in": {"x": "pi0", "m0": "e0_match2_q", "m2": "e2_match2_q"}, "out": {"y0": 0, "y1": 1, "y2": 2}}


# Drive test. Slot 0 drives s0 and s2 to 0, s1 to 1 and then releases s1 (pout 1, poe 0: the level and the enable of a
# signal differ), then A waits for the input s3. A high s3 takes the engine to B, which drives s0 to 1.
DRIVE_PDL = """
ctrl pre=0 msb=1
timing T period=6 e1=2
char LO e0=d0
char HI e0=d1
char HREL e0=d1 e1=rel
cell IN fn="a" a=s3
slot INIT timing=T next=A s0=LO s1=HREL s2=LO
slot A timing=T rep=forever s0=LO
slot B timing=T rep=forever s0=HI
row scope=A when=c:IN goto=B
"""

# Registered copies of the four unregistered outputs of E0
POUT_V = """
module pout4(
    input  wire clk,
    input  wire rst_n,
    input  wire x0, input wire x1, input wire x2, input wire x3,
    output reg  y0, output reg y1, output reg y2, output reg y3
);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            y0 <= 1'b0; y1 <= 1'b0; y2 <= 1'b0; y3 <= 1'b0;
        end else begin
            y0 <= x0; y1 <= x1; y2 <= x2; y3 <= x3;
        end
    end
endmodule
"""
POUT_MAP = {"in": {"x%d" % i: "e0_pout%d" % i for i in range(4)}, "out": {"y%d" % i: i for i in range(4)}}


# Table lookup test. E0 builds the received byte LOOKUP_BYTE from eight samples (a 1 from s0, a 0 from s1), looks it up
# in a 256-byte table in the SRAM macro, and then shows four bits of the answer, one on each of s0..s3.
LOOKUP_BYTE = 0xB6
LOOKUP_TABLE = [(5 * i + 0x96) & 0xFF for i in range(256)]


def lookup_pdl():
    slots = []
    for k in range(8):
        bit_is_one = (LOOKUP_BYTE >> (7 - k)) & 1
        sig = "s1"
        if bit_is_one:
            sig = "s0"
        nxt = "L"
        if k < 7:
            nxt = "S%d" % (k + 1)
        slots.append("slot S%d timing=T6 %s=SMP next=%s" % (k, sig, nxt))
    return """
ctrl pre=0 msb=0
thr 8
timing T6 period=6
timing T14 period=14
timing TS period=6 e1=1 e2=2 e3=3
char SMP e0=smp
char D0 e0=data
char D1 e1=data
char D2 e2=data
char D3 e3=data
%s
slot L timing=T14 next=O
slot O timing=TS s0=D0 s1=D1 s2=D2 s3=D3 next=END
slot END timing=T6 rep=forever
row scope=S7 when=bitcnt goto=L do=lookup
tlu base=2 bytes="%s"
""" % ("\n".join(slots), " ".join("%02X" % v for v in LOOKUP_TABLE))


# Control test, E0: takes four samples of a constant 1, pushes the RX word once, and then changes slot every 6 clocks
# for ever, so that it fetches slot words, and its busy bit is 1, in 5 of 6 clocks.
PUSH_BUSY_PDL = """
ctrl pre=0 msb=1
thr 4
timing T6 period=6
timing T10 period=10
char SMP e0=smp
slot S0 timing=T6 rep=3 s0=SMP next=P
slot P timing=T10 next=Q
slot Q timing=T6 next=R
slot R timing=T6 next=Q
row scope=S0 when=bitcnt goto=P do=push
"""


# ---------------------------------------------------------------- part 4: the scenarios
def start_frames(sc, e0=None, e2=None, bx=None, pinmat=()):
    """Reset, then load the given blocks (word maps) and pin matrix frames. Nothing runs yet."""
    sc.reset()
    if e0:
        sc.frames(engine_frames(0, e0))
    if e2:
        sc.frames(engine_frames(2, e2))
    if bx:
        sc.frames(bx_frames(bx))
    sc.frames(pinmat)


def scenario_events(arch):
    """E0 pushes one RX word and keeps a TX word, E2 pulls its one TX word, the LUT block copies the event nets
    (pulse, level) of E0 and E2 to uio[7:0], the six pins and eight pads carry known levels.

    Shows at the pins: the status words of the host (RX shift registers, pins, flags, FIFO counts, busy bits), the
    four event nets of the LUT block, the RX available and TX empty nets of E0 and E2, the six input-only pins."""
    sc = Scenario(arch)
    bx = compile_bx(EVENTS_V, "events", EVENTS_MAP, arch)
    start_frames(
        sc, e0=asm(PUSH_E0_PDL, 0), e2=asm(PULL_E2_PDL, 2), bx=bx,
        pinmat=pinmat_frames(in_sel={0: 15}, uio={p: uio_word(BO_BASE + p, 1) for p in range(8)}),
    )
    sc.frames(tx_push_frames(0, [0xC3C3C3C3]) + tx_push_frames(2, [0x12345678]))
    sc.pins(0b011010, 0x69)
    sc.frame(soft_reset(0xD))
    sc.frame(run(0xD))
    sc.wait(300)
    sc.note("status of the host: counts, flags, busy, run bits, pins, bo, RX shift registers")
    sc.blk(0xE50, 4)
    sc.blk(0xE51, 4)
    for w in range(0xE52, 0xE58):
        sc.blk(w, 4)
    for r in (0x03, 0x04, 0x05, 0x06, 0x07):
        sc.rd(r)
    sc.chk()
    sc.pins(0b100101, 0x96)
    sc.wait(20)
    sc.note("the same pins inverted")
    sc.blk(0xE51, 4)
    sc.chk()
    return sc


def scenario_peers(arch):
    """E0 and E2 raise flag0 and then copy their peer input to s0 (uo_out[0] for E0, uo_out[1] for E2). The LUT block
    copies uio_in[3:0] to bo0..bo3 (uio_out[3:0]). Three peer selections: E0 = bo0 and E2 = bo3 (with two pin
    patterns), then both default (the flag0 of the ring predecessor), then both the other sibling.

    Shows at the pins: peer selection 0, 1, 2 and 3 of an engine, and the flag0 of the absent engine E1."""
    sc = Scenario(arch)
    bo_pads = {p: uio_word(BO_BASE + p, 1) for p in range(4)}
    pinmat = pinmat_frames(uio=bo_pads, uo={0: uo_word(0, 1), 1: uo_word(8, 1)})
    start_frames(sc, e0=asm(mirror_pdl(6), 0), e2=asm(mirror_pdl(1), 2),
                 bx=compile_bx(COPY4_V, "copy4", COPY4_MAP, arch, peer_sel=(3 << 4) | 2), pinmat=pinmat)
    sc.wait(150)
    sc.frame(soft_reset(0xD))
    sc.frame(run(0xD))
    sc.pins(0, 0b0101)
    sc.wait(200)
    sc.note("E0 peer = bo0, E2 peer = bo3, uio_in[3:0] = 0101: E0 sees 1, E2 sees 0")
    sc.chk()
    sc.blk(0xE52, 4)
    sc.blk(0xE54, 4)
    sc.pins(0, 0b1010)
    sc.wait(200)
    sc.note("uio_in[3:0] = 1010: E0 sees 0, E2 sees 1")
    sc.chk()
    for peer_sel, note in ((0x00, "both default: E0 sees the flag0 of E2 (1), E2 sees the flag0 of E1 (0)"),
                           (0x11, "both the other sibling: E0 sees the flag0 of E1 (0), E2 sees the flag0 of E0 (1)")):
        sc.frame(run(0x5))
        sc.wait(100)
        sc.frame(gpmodel.block_load_frame(0xD30 * 4, peer_sel.to_bytes(4, "little")))
        sc.frame(run(0xD))
        sc.pins(0, 0b0110)
        sc.wait(200)
        sc.note(note)
        sc.chk()
    return sc


def scenario_pads(arch):
    """The pads that the pin matrix ties to engine E1, which is not built: output select 4..7 (E1 s0..s3) with the
    output enable taken from the engine (uio_oe must stay 0), with the enable forced on (uio_out must be 0), and on
    the output-only pins (must be 0). One pin is tied to constant 1 to show that a pin can be 1 at all.

    Shows at the pins: the registered output and output enable of E1 that the top ties off."""
    sc = Scenario(arch)
    uio = {p: uio_word(4 + p, 2) for p in range(4)}
    uio[4] = uio_word(4, 1)
    uio[5] = uio_word(7, 1)
    uio[6] = uio_word(21, 1)
    uo = {p: uo_word(4 + p, 1) for p in range(4)}
    uo[4] = uo_word(21, 1)
    start_frames(sc, pinmat=pinmat_frames(uio=uio, uo=uo))
    sc.wait(50)
    sc.chk()
    return sc


def read_engine_state(sc):
    """Flag, fail and LFSR word and RX shift register of E0 and E2."""
    sc.blk(0xE52, 4)
    sc.blk(0xE54, 4)
    sc.blk(0xE55, 4)
    sc.blk(0xE57, 4)


def scenario_reset(arch):
    """E0 and E2 run a program that leaves flag0 and the RX shift register set and drives s1 high (uo_out[2] and
    uo_out[3]). Then: soft reset of E0 alone, of E2 alone, of the LUT block (its state flip-flops), a hard reset
    (rst_n), and after the hard reset the pins and the run bits only, with no program: both engines must be blank.

    The busy bit of E0 is not read in the last step. The SRAM that holds the slot words of E0 is not cleared by a
    reset, so after the reset E0 runs the old slot words with blank characters and timing sets, and the chip is not
    busy; the model starts with an empty SRAM, where the blank slot 0 changes slot at every clock and the busy bit stays 1.

    Shows at the pins: the soft reset input of each of the three blocks, the soft reset of the event registers that
    feed the LUT block, the hard reset of E2, and the clear sweep after reset for E0 and E2."""
    sc = Scenario(arch)
    pm = pinmat_frames(in_sel={0: 15, 2: 15}, uio={p: uio_word(BO_BASE + p, 1) for p in range(3)},
                       uo={2: uo_word(1, 1), 3: uo_word(9, 1)})
    start_frames(sc, e0=asm(keeper_pdl(6), 0), e2=asm(keeper_pdl(1), 2),
                 bx=compile_bx(STICKY_V, "sticky", STICKY_MAP, arch), pinmat=pm)
    sc.wait(150)
    sc.frame(soft_reset(0xD))
    sc.wait(20)
    sc.frame(run(0xD))
    sc.wait(300)
    sc.note("both engines have run: flag0 set, RX word 0xF, s1 high on uo_out[2] and uo_out[3]")
    sc.chk()
    read_engine_state(sc)
    sc.pins(0, 1)
    sc.wait(20)
    sc.pins(0, 0)
    sc.wait(20)
    sc.frame(run(0x8))
    sc.wait(200)
    sc.note("engines stopped, state kept; soft reset of E0 alone")
    read_engine_state(sc)
    sc.frame(soft_reset(0x1))
    sc.wait(40)
    read_engine_state(sc)
    sc.chk()
    sc.note("soft reset of E2")
    sc.frame(soft_reset(0x4))
    sc.wait(40)
    read_engine_state(sc)
    sc.chk()
    sc.note("LUT block stopped, soft reset, started again: its flip-flops are 0")
    sc.frame(run(0x0))
    sc.wait(20)
    sc.frame(soft_reset(0x8))
    sc.wait(20)
    sc.frame(run(0x8))
    sc.wait(40)
    sc.chk()
    sc.note("engines run again and leave their state; hard reset; the engine state must be gone")
    sc.frame(run(0xD))
    sc.wait(300)
    read_engine_state(sc)
    sc.reset()
    read_engine_state(sc)
    sc.blk(0xE50, 4)
    sc.note("pins and run bits only, no program: E0 and E2 are blank, nothing is driven")
    sc.frames(pinmat_frames(uo={2: uo_word(1, 1), 3: uo_word(9, 1)}))
    sc.wait(150)
    sc.frame(run(0x5))
    sc.wait(300)
    sc.chk()
    read_engine_state(sc)
    sc.blk(0xE50, 3)    # the counts only: the busy bit of the model differs here, see the comment of this scenario
    return sc


def scenario_drive(arch):
    """E0 drives s0 and s2 to 0 and s1 to 1 and releases s1, then follows the input s3 (ui_in[0]): high takes it to a
    slot that drives s0 to 1. The LUT block copies the level of the four E0 signals (pout) to uio_out[3:0]; s0 is on
    uo_out[0]. The input goes high, then low, E0 is stopped and started again.

    Shows at the pins: the unregistered output and output enable of E0 (they differ here: pout 1 with poe 0 on s1, pout
    0 with poe 1 on s0 and s2), and the restart of the E0 slot table when E0 is stopped (a stopped engine goes back to
    slot 0, and its slot word must be read again)."""
    sc = Scenario(arch)
    pm = pinmat_frames(in_sel={0: (8 << 15)}, uio={p: uio_word(BO_BASE + p, 1) for p in range(4)}, uo={0: uo_word(0, 1)})
    start_frames(sc, e0=asm(DRIVE_PDL, 0), bx=compile_bx(POUT_V, "pout4", POUT_MAP, arch), pinmat=pm)
    sc.wait(150)
    sc.frame(soft_reset(0x9))
    sc.wait(20)
    sc.frame(run(0x9))
    sc.wait(200)
    sc.note("waiting in A: s0 = 0, s1 = 1 released, s2 = 0")
    sc.chk()
    sc.pins(0b000001, 0)
    sc.wait(100)
    sc.note("input high: B, s0 = 1")
    sc.chk()
    sc.pins(0, 0)
    sc.wait(50)
    sc.frame(run(0x8))
    sc.wait(200)
    sc.note("input low, E0 stopped: it keeps the pins; the host reads the busy bits")
    sc.chk()
    sc.rd(0x04)
    sc.frame(run(0x9))
    sc.wait(200)
    sc.note("E0 started again at slot 0: s0 = 0")
    sc.chk()
    return sc


def scenario_lookup(arch):
    """E0 receives the byte 0xB6 from constant levels, looks it up in a table in the shared SRAM, and shows four bits of
    the answer on uo_out[3:0]. The table word is read from the macro while the other (absent) engine's port is idle.

    Shows at the pins: a table lookup through the shared SRAM arbiter."""
    sc = Scenario(arch)
    pm = pinmat_frames(in_sel={0: 15 | (14 << 5)}, uo={p: uo_word(p, 1) for p in range(4)})
    start_frames(sc, e0=asm(lookup_pdl(), 0), pinmat=pm)
    sc.wait(150)
    sc.frame(soft_reset(0x1))
    sc.wait(20)
    sc.frame(run(0x1))
    sc.wait(400)
    sc.chk()
    sc.blk(0xE50, 4)
    return sc


def scenario_control(arch):
    """What the host controls and is told. E0 pushes one RX word and is busy most of the time; E2 follows its own input pin
    (ui_in[0]) to uo_out[0]; the s3 input of E0 is another pin (ui_in[1]).

    Shows at the pins: the run bit of E0 does not start E2 and the run bit of E2 does; the busy bit of E0; the interrupt
    of a waiting RX word, on and off by its mask; the RX pop; the FIFO flush; E2 sees its own pins, not those of E0."""
    sc = Scenario(arch)
    pm = pinmat_frames(in_sel={0: 15 | (9 << 15), 2: (8 << 15)}, uo={0: uo_word(8, 1)})
    start_frames(sc, e0=asm(PUSH_BUSY_PDL, 0), e2=asm(DRIVE_PDL, 2), pinmat=pm)
    sc.frames(tx_push_frames(0, [0xA1B2C3D4]))
    sc.wait(150)
    sc.frame(soft_reset(0x5))
    sc.wait(150)
    sc.pins(0b000001, 0)
    sc.frame(run(0x1))
    sc.wait(300)
    sc.note("only E0 runs: busy = E0 (the count bytes only of the status word: byte 3 holds busy), one RX word, one TX word; E2 does not follow its input, which is high")
    sc.chk()
    sc.poll(0x04, 0x0F, 0x01)
    sc.blk(0xE50, 3)
    sc.rd(0x05)
    sc.note("interrupt: off without a mask, on for the waiting RX word of E0, off again without the mask")
    sc.irq()
    sc.frame(irq_mask(0x01))
    sc.irq()
    sc.frame(irq_mask(0x00))
    sc.irq()
    sc.note("the host pops the RX word: the count is 0 and the same mask gives no interrupt")
    sc.frame(rx_pop(0x1))
    sc.blk(0xE50, 3)
    sc.rd(0x05)
    sc.frame(irq_mask(0x01))
    sc.irq()
    sc.frame(irq_mask(0x00))
    sc.note("the host flushes the FIFOs of E0: the TX word is gone")
    sc.frames(word_frames(0, {0xE21: 0x1 << 8}))
    sc.wait(20)
    sc.blk(0xE50, 3)
    sc.note("only E2 runs: with the pin of E0 high and its own low it drives 0, the other way round 1")
    sc.pins(0b000010, 0)
    sc.frame(run(0x4))
    sc.wait(300)
    sc.chk()
    sc.rd(0x04)
    sc.pins(0b000001, 0)
    sc.wait(100)
    sc.chk()
    return sc


SCENARIOS = (
    ("events", scenario_events),
    ("peers", scenario_peers),
    ("pads", scenario_pads),
    ("reset", scenario_reset),
    ("drive", scenario_drive),
    ("lookup", scenario_lookup),
    ("control", scenario_control),
)


def main():
    out_dir = sys.argv[1]
    arch = gpmodel.DEFAULT_ARCH
    if len(sys.argv) > 2:
        arch = sys.argv[2]
    for name, build in SCENARIOS:
        sc = build(arch)
        with open(os.path.join(out_dir, "paths_%s.trace" % name), "w") as fh:
            fh.write("# path trace %s, written by tools/verify/top/make_path_traces.py (format: test/hostlib.py)\n" % name)
            fh.write(sc.text())


if __name__ == "__main__":
    main()
