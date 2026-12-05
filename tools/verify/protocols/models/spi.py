"""SPI reference model. Modes 0-3, controller and target roles, MSB or LSB
first, arbitrary bit count 1..32, CS framing, multi-word CS frames.

Mode = (CPOL << 1) | CPHA:
  mode 0: CPOL=0 CPHA=0  idle low,  sample on rising  (leading),  change on falling
  mode 1: CPOL=0 CPHA=1  idle low,  sample on falling (trailing), change on rising
  mode 2: CPOL=1 CPHA=0  idle high, sample on falling (leading),  change on rising
  mode 3: CPOL=1 CPHA=1  idle high, sample on rising  (trailing), change on falling

Waveform pins: "cs" (active low), "sclk", "mosi", "miso". Timing via exact
Fractions, emitted as integer ns (half-up rounding). sclk_period_ns is the
full clock period; half period = period/2.

Roles: `role` is the role the device under test plays. By default gen_spi returns the
merged bus events (cs, sclk, mosi driven by the controller, miso by the target), the same for either role.
With split=True it returns a dict: "bus" (merged events), "stimulus" (the events the testbench must drive
into the DUT: cs / sclk / mosi when the DUT is the target, miso when the DUT is the controller) and
"expected" (what the DUT must produce, the other pins).
SU/HOLD check params are absolute ns (t_su, t_h). Defaults suit a 1 MHz
clock with 100 ns budgets; tighten per design.
"""

from dataclasses import dataclass, field
from fractions import Fraction

from waveutil import as_sampler, frac, rnd

PIN_CS, PIN_SCLK, PIN_MOSI, PIN_MISO = "cs", "sclk", "mosi", "miso"
CONTROLLER_PINS = (PIN_CS, PIN_SCLK, PIN_MOSI)
TARGET_PINS = (PIN_MISO,)


@dataclass
class SpiViolation:
    t_ns: int
    kind: str
    detail: str = ""


@dataclass
class SpiFrame:
    mosi_words: list
    miso_words: list
    bit_count: int
    msb_first: bool


@dataclass
class SpiResult:
    frames: list = field(default_factory=list)
    violations: list = field(default_factory=list)

    @property
    def ok(self):
        return not self.violations

    @property
    def mosi_words(self):
        return [w for f in self.frames for w in f.mosi_words]

    @property
    def miso_words(self):
        return [w for f in self.frames for w in f.miso_words]


def _mode_cpol_cpha(mode):
    if mode not in (0, 1, 2, 3):
        raise ValueError("mode must be 0..3")
    return (mode >> 1) & 1, mode & 1


def gen_spi(mosi=None, miso=None, *, mode=0, bit_count=8, msb_first=True,
            words_per_cs=None, sclk_period_ns=1000,
            cs_setup_ns=200, cs_hold_ns=200, cs_gap_ns=1000,
            role="controller", start_ns=0, idle_ns=1000, split=False):
    """Generate an SPI bus waveform.

    mosi / miso: lists of integer words, equal length (missing side = zeros).
    Each word is bit_count bits (1..32). words_per_cs=None packs all words
    into a single CS assertion; an int splits into CS frames of that many
    words each.
    Emits (t, pin, value) events on cs/sclk/mosi/miso.
    """
    if role not in ("controller", "target"):
        raise ValueError("role must be 'controller' or 'target'")
    if not 1 <= bit_count <= 32:
        raise ValueError("bit_count must be 1..32")
    cpol, cpha = _mode_cpol_cpha(mode)
    mosi = list(mosi or [])
    miso = list(miso or [])
    n = max(len(mosi), len(miso))
    mosi += [0] * (n - len(mosi))
    miso += [0] * (n - len(miso))
    for w in mosi + miso:
        if not 0 <= w < (1 << bit_count):
            raise ValueError(f"word {w:#x} does not fit in {bit_count} bits")

    period = frac(sclk_period_ns)
    half = period / 2
    mask = (1 << bit_count) - 1
    words = list(zip(mosi, miso))
    frames = [words[i:i + words_per_cs] for i in range(0, len(words), words_per_cs)] \
        if words_per_cs else [words]

    events = []
    level = {PIN_CS: 1, PIN_SCLK: cpol, PIN_MOSI: 0, PIN_MISO: 0}

    def drive(t, pin, v):
        if level[pin] != v:
            events.append((rnd(t), pin, v))
            level[pin] = v

    t = frac(start_ns) + frac(idle_ns)
    drive(t, PIN_CS, 1)
    drive(t, PIN_SCLK, cpol)
    for frame in frames:
        if not frame:
            continue
        bits = []
        for mw, sw in frame:
            for i in range(bit_count):
                idx = (bit_count - 1 - i) if msb_first else i
                bits.append(((mw >> idx) & 1, (sw >> idx) & 1))
        t_cs = t  # cs falls now
        drive(t_cs, PIN_CS, 0)
        # set first data before/at first edge with margin: for CPHA=0 data
        # must be valid cs_setup before the leading edge; for CPHA=1 data
        # may change at the leading edge.
        first_edge = t_cs + frac(cs_setup_ns)
        if cpha == 0:
            drive(t_cs, PIN_MOSI, bits[0][0])
            drive(t_cs, PIN_MISO, bits[0][1])
        t_edge = first_edge
        lead_is_rising = (cpol == 0)
        for bi, (mbit, sbit) in enumerate(bits):
            # leading edge
            v_clk = 1 - cpol
            if cpha == 1:
                drive(t_edge, PIN_MOSI, mbit)
                drive(t_edge, PIN_MISO, sbit)
            drive(t_edge, PIN_SCLK, v_clk)
            # trailing edge
            t_trail = t_edge + half
            drive(t_trail, PIN_SCLK, cpol)
            # data changes for next bit on the trailing edge (CPHA=0) or on
            # next leading edge (CPHA=1); for CPHA=1 nothing to do here
            if cpha == 0 and bi + 1 < len(bits):
                nm, ns_ = bits[bi + 1]
                drive(t_trail, PIN_MOSI, nm)
                drive(t_trail, PIN_MISO, ns_)
            t_edge = t_trail + half
        # CS rises cs_hold after the last (trailing) edge
        t_last = t_edge - half  # time of final trailing edge
        drive(t_last + frac(cs_hold_ns), PIN_CS, 1)
        t = t_last + frac(cs_hold_ns) + frac(cs_gap_ns)
    if split:
        ctl = [e for e in events if e[1] in CONTROLLER_PINS]
        tgt = [e for e in events if e[1] in TARGET_PINS]
        if role == "target":
            return {"bus": events, "stimulus": ctl, "expected": tgt}
        return {"bus": events, "stimulus": tgt, "expected": ctl}
    return events


def check_spi(src, *, mode=0, bit_count=8, msb_first=True,
              t_su=100, t_h=100, t_cs_setup=100, t_cs_hold=100,
              expect_mosi=None, expect_miso=None,
              pin_cs=PIN_CS, pin_sclk=PIN_SCLK, pin_mosi=PIN_MOSI, pin_miso=PIN_MISO,
              t_end_ns=None):
    """Validate an SPI bus waveform; decode all CS frames.

    Checks: SCLK idle == CPOL per frame; CS setup before first clock edge and
    CS hold after the last; SCLK quiet while CS high; per-bit MOSI/MISO
    setup (t_su) and hold (t_h) around the sampling edge; word assembly per
    bit_count/msb_first. expect_mosi / expect_miso: optional lists of all
    expected words (flattened across frames) - mismatch -> violation.
    Returns SpiResult.
    """
    cpol, cpha = _mode_cpol_cpha(mode)
    if not 1 <= bit_count <= 32:
        raise ValueError("bit_count must be 1..32")
    defaults = {pin_cs: 1, pin_sclk: cpol, pin_mosi: 0, pin_miso: 0}
    s = as_sampler(src, defaults=defaults, default=1,
                   t_end_ns=t_end_ns,
                   pins=[pin_cs, pin_sclk, pin_mosi, pin_miso])
    t_end = t_end_ns if t_end_ns is not None else s.t_end + 1
    t_su, t_h = frac(t_su), frac(t_h)
    t_cs_setup, t_cs_hold = frac(t_cs_setup), frac(t_cs_hold)

    result = SpiResult()

    # SCLK edges while CS is high are always a violation.
    cs_edges = s.edges(pin_cs, 0, t_end)
    clk_edges = s.edges(pin_sclk, 0, t_end)
    cs_intervals = []  # low intervals
    cur_lo = None
    cs_level = 1
    for t, v in cs_edges:
        if v == 0:
            cur_lo = t
        elif cur_lo is not None:
            cs_intervals.append((cur_lo, t))
            cur_lo = None
    if cur_lo is not None:
        cs_intervals.append((cur_lo, t_end))
    for t, v in clk_edges:
        if s.value_at(pin_cs, t) == 1:
            result.violations.append(SpiViolation(
                t, "sclk_while_cs_high", "SCLK toggled while CS is deasserted"))

    lead_v = 1 - cpol  # sclk value on leading edges
    for (cs_lo, cs_hi) in cs_intervals:
        # CPOL check
        if s.value_at(pin_sclk, cs_lo) != cpol:
            result.violations.append(SpiViolation(
                cs_lo, "cpol_mismatch",
                f"SCLK not at CPOL={cpol} when CS asserted"))
        edges = [(t, v) for (t, v) in clk_edges if cs_lo <= t < cs_hi]
        if not edges:
            result.violations.append(SpiViolation(cs_lo, "frame_without_clock",
                                                  "CS asserted but no SCLK edges"))
            continue
        if frac(edges[0][0]) - frac(cs_lo) < t_cs_setup:
            result.violations.append(SpiViolation(
                edges[0][0], "cs_setup",
                f"first SCLK edge {edges[0][0] - cs_lo} ns after CS low (< {t_cs_setup})"))
        if frac(cs_hi) - frac(edges[-1][0]) < t_cs_hold:
            result.violations.append(SpiViolation(
                cs_hi, "cs_hold",
                f"CS rose {cs_hi - edges[-1][0]} ns after last SCLK edge (< {t_cs_hold})"))
        # sample edges: leading edges are those driving sclk to lead_v
        sample_idx = 0 if cpha == 0 else 1  # leading sample if CPHA=0 else trailing
        lead_edges = [(t, v) for (t, v) in edges if v == lead_v]
        trail_edges = [(t, v) for (t, v) in edges if v != lead_v]
        sample_edges = lead_edges if sample_idx == 0 else trail_edges
        bits = list(zip(sample_edges, [s.value_at(pin_mosi, t) for t, _ in sample_edges],
                        [s.value_at(pin_miso, t) for t, _ in sample_edges]))
        # setup/hold per data pin around every sample edge
        for t_s, _ in sample_edges:
            for pin in (pin_mosi, pin_miso):
                tp = s.last_change_before(pin, t_s)
                if tp is not None and frac(t_s) - frac(tp) < t_su:
                    result.violations.append(SpiViolation(
                        t_s, "setup_violation",
                        f"{pin} changed {t_s - tp} ns before sampling edge (< {t_su})"))
                tn = s.next_change_at_or_after(pin, t_s)
                if tn is not None and frac(tn) - frac(t_s) < t_h:
                    result.violations.append(SpiViolation(
                        t_s, "hold_violation",
                        f"{pin} changed {tn - t_s} ns after sampling edge (< {t_h})"))
        if len(bits) % bit_count:
            result.violations.append(SpiViolation(
                cs_lo, "ragged_word",
                f"frame has {len(bits)} bits, not a multiple of bit_count={bit_count}"))
        mosi_words, miso_words = [], []
        for w in range(len(bits) // bit_count):
            mw = sw = 0
            for i in range(bit_count):
                _, mbit, sbit = bits[w * bit_count + i]
                if msb_first:
                    mw = (mw << 1) | mbit
                    sw = (sw << 1) | sbit
                else:
                    mw |= mbit << i
                    sw |= sbit << i
            mosi_words.append(mw)
            miso_words.append(sw)
        result.frames.append(SpiFrame(mosi_words, miso_words, bit_count, msb_first))

    if expect_mosi is not None and list(expect_mosi) != result.mosi_words:
        result.violations.append(SpiViolation(
            0, "data_mismatch", f"MOSI words {result.mosi_words} != expected {list(expect_mosi)}"))
    if expect_miso is not None and list(expect_miso) != result.miso_words:
        result.violations.append(SpiViolation(
            0, "data_mismatch", f"MISO words {result.miso_words} != expected {list(expect_miso)}"))
    return result
