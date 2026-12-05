"""golden.py: protocol checks for the scenarios.

Reference checkers used (models/ in this suite): uart.py (gen_uart, check_uart), manchester.py (gen_frame,
check_frame), ws2812.py, spi.py, onewire.py. Where no checker in models/ covers a behaviour (USB SE0 classes, the CRC-8
glue), the check below is its own reference, written from the protocol numbers, not from the RTL. Each check returns a
list of (name, ok, detail). A check is built so that an empty or wrong run fails it (tests/test_checks.py proves that).
"""
from fractions import Fraction

from . import paths

paths.setup_imports()
import uart as uart_model          # noqa: E402
import manchester as manch_model   # noqa: E402
import ws2812 as ws_model          # noqa: E402
import spi as spi_model            # noqa: E402
import onewire as ow_model         # noqa: E402


def ev_from_uart_model(events):
    """Reference UART generator events [(t, pin, v)] -> [(t, v)]."""
    return [(t, v) for (t, _p, v) in events]


def uart9_rx(res, pad, baud, frames, word_shift=22):
    """9-bit UART receive: the stimulus on `pad` decodes (check_uart, 9 data bits) to `frames` [(value9)], and engine 0
    pushed one RX word per frame with the 9 data bits at word_shift and the stop bit (1) at bit 31."""
    out = []
    ev = [(t, "tx", v) for (t, v) in res.bus(pad)]
    g = uart_model.check_uart(ev, data_bits=9, baud=baud, t_end_ns=res.t_end())
    got_frames = [(f.data | (0x100 if f.is_address else 0)) for f in g.frames]
    out.append(("reference check_uart decodes the stimulus", g.ok and got_frames == list(frames),
                "decoded %s, expected %s, violations %s" % (
                    [hex(x) for x in got_frames], [hex(x) for x in frames], g.violations)))
    words = res.fifo_words(0)
    vals = [(w >> word_shift) & 0x1FF for w in words]
    stops = [(w >> 31) & 1 for w in words]
    ok = len(words) == len(frames) and vals == list(frames) and all(s == 1 for s in stops)
    out.append(("E0 RX FIFO holds one word per frame, data = golden decode", ok,
                "words %s -> data %s stop %s" % (["%08x" % w for w in words], [hex(v) for v in vals], stops)))
    other = [(e, "%08x" % w) for (e, w, _k) in res.fifo if e != 0]
    out.append(("no words on other engines", not other, str(other)))
    out.append(("no FIFO overflow (REG 0x07 = 0)", res.ovf == 0, "ovf %02x" % res.ovf))
    return out


def manchester_rx(res, pad, bit_rate, preamble, sfd, payload, engine=2):
    """Manchester receive: the stimulus decodes with check_frame (polarity 'inverted' = IEEE 802.3: 1 = rising
    mid-bit edge) to preamble + sfd + payload, and `engine` pushed exactly one word equal to the last 32 bits of the
    frame, first bit highest."""
    out = []
    wave = {"LINE": res.bus(pad)}
    g = manch_model.check_frame(wave, bit_rate=bit_rate, polarity="inverted", preamble=preamble, sfd=sfd,
                             expect_payload=payload)
    out.append(("reference manchester.check_frame decodes the stimulus", bool(g.ok),
                "errors %s decoded %s" % (g.errors, g.decoded)))
    bits = []
    for b in bytes(preamble) + bytes([sfd]) + bytes(payload):
        bits += [(b >> i) & 1 for i in range(7, -1, -1)]
    want = 0
    for b in bits[-32:]:
        want = (want << 1) | b
    words = res.fifo_words(engine)
    ok = len(words) == 1 and words[0] == want
    out.append(("E%d pushed one word = last 32 frame bits" % engine, ok,
                "words %s expected %08x" % (["%08x" % w for w in words], want)))
    other = [(e, "%08x" % w) for (e, w, _k) in res.fifo if e != engine]
    out.append(("no words on other engines", not other, str(other)))
    out.append(("no FIFO overflow (REG 0x07 = 0)", res.ovf == 0, "ovf %02x" % res.ovf))
    return out


def manchester_stim(bit_rate, preamble, sfd, payload, t0):
    """Reference Manchester gen_frame (polarity 'inverted') as [(t_ns, level)], shifted by t0 ns."""
    w = manch_model.gen_frame(bytes(payload), bit_rate=bit_rate, polarity="inverted", preamble=bytes(preamble),
                           sfd=sfd, t0=0)
    return [(Fraction(t) + t0, v) for (t, v) in w["LINE"]][1:]


def ws2812_fwd(res, din, dout, pixels):
    """WS2812 forward: the stimulus on `din` is a valid WS2812 frame of `pixels` (ws2812.check_frame); engine 0 pushed the first
    pixel as the low 24 bits (G R B, MSB first) of one RX word; `dout` carries pixels[1:] as a valid WS2812 frame
    (check_frame on the chip output, timing within the datasheet tolerances, reset gap > 50 us)."""
    out = []

    def wave(pad):
        ev = res.bus(pad)
        if ev:
            ev = ev + [(res.t_end(), ev[-1][1])]
        return {"DIN": ev}
    g = ws_model.check_frame(wave(din), expected=list(pixels))
    out.append(("reference ws2812.check_frame on the DIN stimulus", bool(g.ok), "errors %s" % (g.errors[:4],)))
    g2 = ws_model.check_frame(wave(dout), expected=list(pixels[1:]))
    out.append(("reference ws2812.check_frame on the chip DO output = pixels 2..n", bool(g2.ok),
                "errors %s decoded %s" % (g2.errors[:4], g2.decoded)))
    r, gg, b = pixels[0]
    want = (gg << 16) | (r << 8) | b
    words = res.fifo_words(0)
    ok = len(words) == 1 and (words[0] & 0xFFFFFF) == want
    out.append(("E0 pushed the first pixel (low 24 bits, GRB)", ok,
                "words %s expected low 24 bits %06x" % (["%08x" % w for w in words], want)))
    other = [(e, "%08x" % w) for (e, w, _k) in res.fifo if e != 0]
    out.append(("no words on other engines", not other, str(other)))
    out.append(("no FIFO overflow (REG 0x07 = 0)", res.ovf == 0, "ovf %02x" % res.ovf))
    return out


def ws2812_stim(pixels, t0, reset_ns):
    w = ws_model.gen_frame(list(pixels), rate="800k", t0=0, reset_ns=reset_ns)
    return [(Fraction(t) + t0, v) for (t, v) in w["DIN"]][1:]


# ---------------------------------------------------------------- own decoders (no checker in models/ covers these)
def _intervals(lv_a, lv_b, T, pred):
    """[(k0, k1)] clock ranges where pred(a, b) holds (k1 exclusive)."""
    out, k0 = [], None
    for k, (a, b) in enumerate(zip(lv_a, lv_b)):
        if pred(a, b):
            if k0 is None:
                k0 = k
        elif k0 is not None:
            out.append((k0, k))
            k0 = None
    if k0 is not None:
        out.append((k0, len(lv_a)))
    return out


def usb_se0(res, dp, dm, rst_pad, sus_pad, det_rst_ns=2500, susp_ns=3_000_000, slack_ns=300, susp_slack_ns=100_000):
    """USB low-speed SE0 classes (own reference, written from USB 2.0 7.1.7.3 / 7.1.7.6 numbers, not from the RTL): every SE0 shorter than
    det_rst_ns is one EOP / keep-alive (one RX word each); during an SE0 of det_rst_ns or more `rst_pad` rises
    between det_rst_ns and det_rst_ns + slack after the SE0 start and falls within slack after its end; `sus_pad`
    rises between susp_ns and susp_ns + susp_slack after the last bus edge and falls within slack after the next
    edge; both are low at every other time."""
    out = []
    T = res.T
    a, b = res.level_list(dp), res.level_list(dm)
    n = len(a)
    se0 = _intervals(a, b, T, lambda x, y: x == 0 and y == 0)
    short = [(k0, k1) for (k0, k1) in se0 if (k1 - k0) * T < det_rst_ns and k1 < n]
    long_ = [(k0, k1) for (k0, k1) in se0 if (k1 - k0) * T >= det_rst_ns]
    words = res.fifo_words(0)
    out.append(("one RX word per short SE0 (EOP / keep-alive)", len(words) == len(short) and n > 0,
                "%d words, %d short SE0 %s" % (len(words), len(short),
                                              [(int(k0 * T), int((k1 - k0) * T)) for k0, k1 in short])))
    # expected RESET level per clock
    exp_r = [None] * n           # None = don't care (inside the slack), else 0 / 1
    for k in range(n):
        exp_r[k] = 0
    sl = int(slack_ns / T) + 1
    for (k0, k1) in long_:
        on = k0 + int(det_rst_ns / T)
        for k in range(max(0, on - 1), min(n, on + sl)):
            exp_r[k] = None
        for k in range(on + sl, min(n, k1)):
            exp_r[k] = 1
        for k in range(k1, min(n, k1 + sl)):
            exp_r[k] = None
    # expected SUSPEND level per clock: from the edges of D+ / D-
    edges = [k for k in range(1, n) if a[k] != a[k - 1] or b[k] != b[k - 1]]
    exp_s = [0] * n
    marks = [0] + edges + [n]
    ss = int(susp_slack_ns / T) + 1
    n_susp = 0
    for i in range(len(marks) - 1):
        k_last, k_next = marks[i], marks[i + 1]
        on = k_last + int(susp_ns / T)
        if on < k_next:
            n_susp += 1
            for k in range(on, min(k_next, on + ss)):
                exp_s[k] = None
            for k in range(on + ss, k_next):
                exp_s[k] = 1
            for k in range(k_next, min(n, k_next + sl)):
                exp_s[k] = None
    r, s = res.level_list(rst_pad), res.level_list(sus_pad)

    def cmp(lv, ex, nm):
        bad = [k for k in range(n) if ex[k] is not None and lv[k] != ex[k]]
        return (nm, n > 0 and not bad, "%d clocks wrong, first %s" % (len(bad), bad[:5]))
    out.append(cmp(r, exp_r, "RESET out follows SE0 >= 2.5 us (%d long SE0)" % len(long_)))
    out.append(cmp(s, exp_s, "SUSPEND out after 3 ms idle (%d idle periods)" % n_susp))
    out.append(("stimulus has short SE0, long SE0 and a 3 ms idle", bool(short) and bool(long_) and n_susp > 0,
                "%d %d %d" % (len(short), len(long_), n_susp)))
    out.append(("no FIFO overflow (REG 0x07 = 0)", res.ovf == 0, "ovf %02x" % res.ovf))
    return out


def spi_target(res, cs, sclk, mosi, miso, cmds, status, reply, t_su=20, t_h=20):
    """SPI target: the SPI model (check_spi, mode 0, MSB first) decodes the bus (controller pins from the stimulus, MISO
    from the chip pad) as MOSI = cmd, 0 and MISO = status, reply(cmd) in every CS frame, with MISO setup / hold of
    t_su / t_h ns around each SCK rise. t_su = 20 ns is the chosen value (a 4 MHz controller's input setup); the checker's
    default 100 ns would need the first MISO bit 100 ns before a rise that comes 125 ns after the SCK fall."""
    ev = []
    dflt = {"cs": 1, "sclk": 0, "mosi": 0, "miso": 0}        # check_spi's own idle defaults (mode 0)
    for pad, nm in ((cs, "cs"), (sclk, "sclk"), (mosi, "mosi"), (miso, "miso")):
        b = res.bus(pad)
        if b and b[0][1] == dflt[nm]:
            b = b[1:]               # an event at t = 0 that does not change the level reads as a toggle in check_spi
        ev += [(t, nm, v) for (t, v) in b]
    ev.sort(key=lambda x: x[0])
    g = spi_model.check_spi(ev, mode=0, bit_count=8, msb_first=True, t_su=t_su, t_h=t_h,
                         t_cs_setup=100, t_cs_hold=100, t_end_ns=res.t_end())
    want_mosi = []
    want_miso = []
    for c in cmds:
        want_mosi += [c, 0]
        want_miso += [status, reply[c]]
    out = [("reference check_spi: no timing violation", bool(g.ok) and len(ev) > 0, str(g.violations[:3])),
           ("MOSI words = commands", g.mosi_words == want_mosi, "%s vs %s" % (
               [hex(x) for x in g.mosi_words], [hex(x) for x in want_mosi])),
           ("MISO words = status, reply(cmd) (table lookup)", g.miso_words == want_miso, "%s vs %s" % (
               [hex(x) for x in g.miso_words], [hex(x) for x in want_miso])),
           ("no FIFO overflow (REG 0x07 = 0)", res.ovf == 0, "ovf %02x" % res.ovf)]
    return out


def spi_stim(cmds, sclk_period_ns, t0):
    ev = spi_model.gen_spi(mosi=[w for c in cmds for w in (c, 0)], mode=0, bit_count=8, msb_first=True,
                        words_per_cs=2, sclk_period_ns=sclk_period_ns, cs_setup_ns=200, cs_hold_ns=200,
                        cs_gap_ns=2000, role="controller", start_ns=t0, idle_ns=1000)
    out = {"cs": [], "sclk": [], "mosi": []}
    for (t, p, v) in ev:
        if p in out:
            out[p].append((Fraction(t), v))
    return out


def onewire_master(t0, cmd, n_read):
    """Master side of reset + 8 write slots (cmd, LSB first) + n_read read slots on an open-drain line, with the
    onewire.py constants (reset 480 us, slot 120 us, write-0 low 110 us, write-1 low 6 us, read start 6 us).
    Returns ([(t, level)], t_write0, t_read0, t_end)."""
    ev = []
    t = Fraction(t0)
    ev += [(t, 0), (t + ow_model.RESET_LOW_TYP, 1)]
    t += 2 * ow_model.RESET_LOW_TYP                       # tRSTH: the master listens 480 us for the presence
    t_w0 = t
    for i in range(8):
        low = 110_000 if ((cmd >> i) & 1) == 0 else 6_000
        ev += [(t, 0), (t + low, 1)]
        t += ow_model.SLOT_MAX
    t_r0 = t
    for i in range(n_read):
        ev += [(t, 0), (t + 6_000, 1)]
        t += ow_model.SLOT_MAX
    return ev, t_w0, t_r0, t


def onewire_target(res, pad, cmd, reply, t_w0, t_r0):
    """1-Wire target: on the line as seen on the pad (wired-AND of master and chip), check_reset finds a valid presence
    pulse (delay 15-60 us, width 60-240 us); check_write_byte decodes the master's command; check_read_byte
    decodes the chip's reply on the read slots (checked on a copy of the line with the write slots cut out, since
    the checker takes the first 8 slots after the reset); the chip pushed the command as bits 31:24 of one word."""
    out = []
    bus = res.bus(pad)
    if bus:
        bus = bus + [(res.t_end(), bus[-1][1])]
    r = ow_model.check_reset({ow_model.LINE: bus})
    out.append(("reference check_reset: presence pulse from the chip", bool(r.ok), str(r.errors)))
    w = ow_model.check_write_byte({ow_model.LINE: [e for e in bus if e[0] < t_r0 - 1000]}, expected=cmd)
    out.append(("reference check_write_byte decodes the command", bool(w.ok), "%s %s" % (w.errors, w.decoded)))
    cut = [e for e in bus if not (t_w0 - 1000 <= e[0] < t_r0 - 1000)]
    rd = ow_model.check_read_byte({ow_model.LINE: cut}, expected=reply)
    out.append(("reference check_read_byte decodes the chip's reply", bool(rd.ok), "%s %s" % (rd.errors, rd.decoded)))
    words = res.fifo_words(0)
    ok = len(words) == 1 and (words[0] >> 24) == cmd
    out.append(("E0 pushed the command byte (bits 31:24)", ok, "words %s" % (["%08x" % x for x in words],)))
    out.append(("no FIFO overflow (REG 0x07 = 0)", res.ovf == 0, "ovf %02x" % res.ovf))
    return out


def uart9_words(frames):
    """RX words of uart9_multidrop.pdl after each frame (from its documented layout: 10 bits shift in at bit 31 per frame,
    stop bit last, so the word is (previous >> 10) | ((0x200 | value9) << 22)); reset value 0."""
    w, out = 0, []
    for v in frames:
        w = ((w >> 10) | ((0x200 | v) << 22)) & 0xFFFFFFFF
        out.append(w)
    return out


def bridge_spi(res, cs, sclk, mosi, baud, frames, uart_pad):
    """UART-to-SPI bridge: the UART model decodes the stimulus to `frames`; the SPI model (mode 0, 32-bit words) decodes
    the chip's CS / SCK / MOSI outputs to exactly the RX words E0 makes for those frames, in order; the first 4 also
    sit in E0's own RX FIFO (a piped push fills the own RX FIFO too; it holds 4, the rest overflow
    because the host does nothing during the run); E2's TX FIFO never overflowed."""
    out = []
    ev = [(t, "tx", v) for (t, v) in res.bus(uart_pad)]
    g = uart_model.check_uart(ev, data_bits=9, baud=baud, t_end_ns=res.t_end())
    got = [(f.data | (0x100 if f.is_address else 0)) for f in g.frames]
    out.append(("reference check_uart decodes the stimulus", g.ok and got == list(frames), str([hex(x) for x in got])))
    want = uart9_words(frames)
    sev = []
    dflt = {"cs": 1, "sclk": 0, "mosi": 0, "miso": 0}
    for pad, nm in ((cs, "cs"), (sclk, "sclk"), (mosi, "mosi")):
        b = res.bus(pad)
        if b and b[0][1] == dflt[nm]:
            b = b[1:]
        sev += [(t, nm, v) for (t, v) in b]
    sev.sort(key=lambda x: x[0])
    sp = spi_model.check_spi(sev, mode=0, bit_count=32, msb_first=True, t_su=50, t_h=50, t_end_ns=res.t_end())
    out.append(("reference check_spi on the chip SPI output: no violation", bool(sp.ok) and len(sev) > 0,
                str(sp.violations[:3])))
    out.append(("SPI words = E0 RX words of the frames, in order", sp.mosi_words == want, "%s vs %s" % (
        ["%08x" % x for x in sp.mosi_words], ["%08x" % x for x in want])))
    w0 = res.fifo_words(0)
    out.append(("E0 own RX FIFO holds the first 4 words", w0 == want[:4], str(["%08x" % x for x in w0])))
    e2_tx_ovf = (res.status >> (16 + 6)) & 1
    out.append(("E2 TX FIFO did not overflow (0xE50 bit 22)", e2_tx_ovf == 0 and len(sev) > 0,
                "status %08x" % res.status))
    return out


def uart9_multidrop(res, pad, baud, frames, own):
    """9-bit multidrop UART target: the UART model (data_bits=9; bit 8 = address mark) decodes the stimulus to `frames`;
    the expected pushes follow the multidrop rule written from the multidrop protocol, not from the RTL: an address frame
    equal to `own` selects, any other address frame deselects, data frames are pushed only while selected. Each pushed
    word must be the RX word of that frame (documented layout, uart9_words)."""
    out = []
    ev = [(t, "tx", v) for (t, v) in res.bus(pad)]
    g = uart_model.check_uart(ev, data_bits=9, baud=baud, t_end_ns=res.t_end())
    got = [(f.data | (0x100 if f.is_address else 0)) for f in g.frames]
    out.append(("reference check_uart decodes the stimulus", g.ok and got == list(frames),
                "decoded %s" % ([hex(x) for x in got],)))
    allw = uart9_words(frames)
    sel = False
    want = []
    for v, w in zip(frames, allw):
        if v & 0x100:
            sel = (v & 0xFF) == own
        elif sel:
            want.append(w)
    words = res.fifo_words(0)
    out.append(("E0 pushed exactly the data frames sent while selected", words == want and len(want) > 0,
                "words %s expected %s" % (["%08x" % x for x in words], ["%08x" % x for x in want])))
    other = [(e, "%08x" % w) for (e, w, _k) in res.fifo if e != 0]
    out.append(("no words on other engines", not other, str(other)))
    out.append(("no FIFO overflow (REG 0x07 = 0)", res.ovf == 0, "ovf %02x" % res.ovf))
    return out


def crc8_bits(bits, poly=0x07):
    """CRC-8, MSB-first bit stream, init 0, no reflection, no final XOR (own reference, from the polynomial)."""
    c = 0
    for b in bits:
        fb = ((c >> 7) & 1) ^ (b & 1)
        c = (c << 1) & 0xFF
        if fb:
            c ^= poly
    return c


def crc8_bx(res, miso_bytes):
    """CRC-8 glue in the bx_block: the final CRC on the pads (crc[5:0] = uo_out[5:0], crc[7:6] = uio[4:3]) equals CRC-8 over the
    MISO bytes in wire order (MSB first)."""
    bits = []
    for b in miso_bytes:
        bits += [(b >> i) & 1 for i in range(7, -1, -1)]
    want = crc8_bits(bits)
    if not res.rows:
        return [("bx crc8_glue: final CRC-8 of the MISO bits", False, "no rows")]
    r = res.rows[-1]
    got = (r[3] & 0x3F) | (((r[0] >> 3) & 1) << 6) | (((r[0] >> 4) & 1) << 7)
    return [("bx crc8_glue: final CRC-8 of the MISO bits", got == want and len(bits) > 0,
             "pads %02x expected %02x over %d bits" % (got, want, len(bits)))]
