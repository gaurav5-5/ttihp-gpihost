"""scenarios.py: the protocol scenarios. Each entry builds a Scenario whose checks(res) returns [(name, ok, detail)].

The 10 MHz Manchester receiver on E2 is run at two clocks and has one entry per clock.
"""
from fractions import Fraction

from . import golden, paths
from .scenario import Scenario

paths.setup_imports()
import uart as uart_model  # noqa: E402
import mil1553 as m1553_model  # noqa: E402

T50 = Fraction(20)


def uart9_multidrop():
    baud = 115200
    # own address 0xA5: select, data 0x3C 0xC3 (pushed), address 0x00: deselect, data 0x55 (dropped), address 0xA5, data 0xAA
    # (pushed), address FF (deselect), data 0F (dropped)
    frames = [0x1A5, 0x03C, 0x0C3, 0x100, 0x055, 0x1A5, 0x0AA, 0x1FF, 0x00F]
    payload = [(v & 0xFF, bool(v >> 8)) for v in frames]
    ev = uart_model.gen_uart(payload, data_bits=9, baud=baud, idle_ns=20000)
    stim = golden.ev_from_uart_model(ev)
    t_last = max(t for t, _v in stim)
    nclk = int((t_last + 11 * Fraction(10**9, baud) + 20000) / T50)   # the last edge can be the first data bit
    sc = Scenario(
        name="uart9_multidrop", title="9-bit multidrop UART target at 115200 baud", clk_ns=T50, nclk=nclk,
        engines={0: "programs/uart9_multidrop.pdl"}, in_sel={0: ["P8", "0", "0", "0"]}, uo={"U0": "E0.0"},
        ext={"P8": stim}, idle={"P8": 1}, drain=1000,
        spec="9-bit multidrop UART target: address frames select or deselect, data only while selected. Uses the "
             "match1 / match2 lines, flag0 raise / lower, row time windows, push.",
        readme="E0 is a 9-bit multidrop UART target with own address 0xA5 at 115200 baud on ui_in[0]. Nine frames: "
               "address 0xA5 (selects), data 0x3C and 0xC3 (pushed), address 0x00 (deselects), data 0x55 (dropped), "
               "address 0xA5, data 0xAA (pushed), address 0xFF, data 0x0F (dropped). Each pushed RX word has bit 31 = stop bit and "
               "bits 30:22 = the 9 data bits. The reference UART checker (models/uart.py check_uart, data_bits=9) decodes the stimulus; "
               "the expected pushes follow the multidrop rule (golden.uart9_multidrop).",
    )
    sc.checks = lambda res: golden.uart9_multidrop(res, "P8", baud, frames, 0xA5)
    return sc


def _manch(mhz):
    T = Fraction(1000, mhz)
    bit_rate = 10_000_000
    preamble, sfd, payload = b"\xaa", 0xAB, b"\x5a\x96"
    stim = golden.manchester_stim(bit_rate, preamble, sfd, payload, t0=Fraction(1000))
    nclk = int((Fraction(1000) + 32 * 100 + 2000) / T)
    sc = Scenario(
        name="manchester_rx_10m_e2_%dmhz" % mhz, title="Manchester 10 Mbit/s receive on E2 at %d MHz" % mhz, clk_ns=T,
        nclk=nclk, engines={2: "programs/manchester_rx_10m_e2.pdl"}, in_sel={2: ["P8", "0", "0", "0"]}, uo={"U0": "E2.0"},
        ext={"P8": stim}, idle={"P8": 0},
        spec="Manchester receive on E2 at 40 and 60 MHz: each edge is classified by the time since the last accepted "
             "edge (0.75 T window); uses the latch slot table of E2, its 1-clock minimum slot and row time windows.",
        readme="E2 (latch slot table) receives one 32-bit Manchester frame (preamble 0xAA, SFD 0xAB, payload 5A 96) "
               "at 10 Mbit/s with a %d MHz clock (one bit = %s clocks) from ui_in[0], classifies every edge by the "
               "time since the last accepted edge (accept from 4 clocks, frame end after 8 quiet clocks) and pushes "
               "the frame as one RX word. The same program runs at 40 and 60 MHz. The reference Manchester checker "
               "(check_frame, polarity inverted = IEEE 802.3) decodes the same stimulus." % (mhz, mhz // 10),
    )
    sc.checks = lambda res: golden.manchester_rx(res, "P8", bit_rate, preamble, sfd, payload, engine=2)
    return sc


def spi_target_lookup():
    cmds = [0x3C, 0xC2, 0x00, 0xFF]
    reply = [((c * 37) + 11) & 0xFF for c in range(256)]          # = spi_reply.hex
    st = golden.spi_stim(cmds, 250, t0=2000)
    t_last = max(t for p in st.values() for (t, _v) in p)
    nclk = int((t_last + 3000) / T50)
    sc = Scenario(
        name="spi_target_lookup", title="SPI target mode 0, late SS, 4 MHz, reply by 256-entry table lookup",
        clk_ns=T50, nclk=nclk, engines={0: "programs/spi_target_lookup.pdl"}, in_sel={0: ["P8", "P9", "P10", "0"]},
        uio={"P0": {"src": "E0.3", "oe": "eng"}}, ext={"P8": st["cs"], "P9": st["sclk"], "P10": st["mosi"]},
        idle={"P8": 1, "P9": 0, "P10": 0, "P0": 1}, tx_init={0: [0xA5000000] * len(cmds)},
        spec="SPI target, mode 0, late chip select (the first MISO bit leaves at the SS fall), SCK 4 MHz; the reply "
             "byte comes from the 256-entry table lookup in the SRAM macro; the status byte is a TX FIFO pull at SS fall.",
        readme="E0 is an SPI mode-0 target at SCK 4 MHz (SS_n ui_in[0], SCK ui_in[1], MOSI ui_in[2], MISO uio[0] "
               "driven only while SS_n is low). Each CS frame has two bytes: MISO sends the status 0xA5 (a TX FIFO "
               "word the host wrote, pulled at the SS fall, first bit driven from the SS fall) while MOSI sends a "
               "command; the reply byte (37 cmd + 11) mod 256 comes from a 256-entry table in the SRAM macro (table "
               "lookup at the 8th SCK rise) and goes out in the second byte. The reference SPI checker (check_spi) decodes "
               "the bus. Four commands, 0x3C 0xC2 0x00 0xFF.",
    )
    sc.checks = lambda res: golden.spi_target(res, "P8", "P9", "P10", "P0", cmds, 0xA5, reply)
    return sc


def onewire_target():
    cmd, reply = 0xBE, 0x5C
    ev, t_w0, t_r0, t_e = golden.onewire_master(20000, cmd, 8)
    nclk = int((t_e + 20000) / T50)
    sc = Scenario(
        name="onewire_target", title="1-Wire target: reset by length, presence, write and read slots",
        clk_ns=T50, nclk=nclk, engines={0: "programs/onewire_target.pdl"}, in_sel={0: ["P0", "0", "0", "0"]},
        uio={"P0": {"src": "E0.1", "oe": "eng", "od": True}}, wired=["P0"], ext={"P0": ev}, idle={"P0": 1},
        tx_init={0: [reply]},
        spec="1-Wire target: reset recognised by its length, presence pulse, write slots and read slots; rows on edge "
             "cells, data / release actions, the bit counter, push and pull, an open-drain uio pad.",
        readme="E0 is a 1-Wire target on uio[0] (open drain; the test bench models the bus as a wired AND with a "
               "pull-up). The master sends a 480 us reset; the chip answers with a presence pulse (30 us after the "
               "release, 120 us long), receives the command byte 0xBE in eight write slots (sampled 30 us after "
               "each fall; pushed to the host as bits 31:24 of one RX word) and sends the byte 0x5C (a TX FIFO word "
               "the host wrote) in eight read slots (a 0 bit holds the line low for 30 us). The reference 1-Wire checker "
               "(check_reset, check_write_byte, check_read_byte) checks the line.",
    )
    sc.checks = lambda res: golden.onewire_target(res, "P0", cmd, reply, t_w0, t_r0)
    return sc


def ws2812_forward():
    pixels = [(0x12, 0xA5, 0x3C), (0xF0, 0x0F, 0x81), (0x55, 0xAA, 0x01)]     # (r, g, b)
    stim = golden.ws2812_stim(pixels, t0=Fraction(2000), reset_ns=60000)
    nclk = int((Fraction(2000) + len(pixels) * 24 * 1250 + 60000 + 5000) / T50)
    sc = Scenario(
        name="ws2812_forward", title="WS2812 receive the first pixel, forward the rest", clk_ns=T50, nclk=nclk,
        engines={0: "programs/ws2812_forward.pdl"}, in_sel={0: ["P8", "0", "0", "0"]}, uo={"U0": "E0.1"},
        ext={"P8": stim}, idle={"P8": 0},
        spec="WS2812: receive the first 24 bits, forward the rest re-timed, reset gap > 50 us; drive-data from the "
             "newest RX bit, the bit counter line, push, the pin matrix output select.",
        readme="E0 receives a 3-pixel WS2812 frame (800 kbit/s) on ui_in[0], pushes the first pixel (GRB, low 24 "
               "bits of one RX word) and forwards pixels 2 and 3 on uo_out[0] with re-timed pulses (0.4 / 0.8 us "
               "high), one bit cell behind DIN. The reference WS2812 checker (check_frame) checks the DIN stimulus and the "
               "chip's DO output (pulse widths within the datasheet tolerance, reset gap > 50 us).",
    )
    sc.checks = lambda res: golden.ws2812_fwd(res, "P8", "U0", pixels)
    return sc


def usb_ls_se0():
    bt = Fraction(2000, 3)                      # low-speed bit time, ns
    dp, dm = [], []                              # idle J: D+ 0, D- 1

    def state(t, st):                            # st: "J", "K", "SE0"
        lv = {"J": (0, 1), "K": (1, 0), "SE0": (0, 0)}[st]
        dp.append((t, lv[0]))
        dm.append((t, lv[1]))
    t = Fraction(5000)
    state(t, "SE0")                              # keep-alive: SE0 for 2 bit times, then J
    t += 2 * bt
    state(t, "J")
    t += 15000
    for st in ("K", "J", "K", "K", "J"):         # some packet activity
        state(t, st)
        t += bt
    state(t, "SE0")                              # its EOP
    t += 2 * bt
    state(t, "J")
    t += 10000
    state(t, "SE0")                              # bus reset: 10 us of SE0 (USB: >= 10 ms; detection at 2.5 us)
    t += 10000
    state(t, "J")
    t += 3_200_000                               # 3.2 ms idle: suspend
    state(t, "K")                                # resume signalling (shortened to 20 us)
    t += 20000
    state(t, "SE0")
    t += 2 * bt
    state(t, "J")
    t += 20000
    nclk = int(t / T50)
    sc = Scenario(
        name="usb_ls_se0", title="USB low-speed SE0 by length: EOP / keep-alive, reset, suspend", clk_ns=T50,
        nclk=nclk, engines={0: "programs/usb_ls_se0.pdl"}, in_sel={0: ["P8", "P9", "0", "0"]},
        uo={"U1": "E0.2", "U2": "E0.3"}, ext={"P8": dp, "P9": dm}, idle={"P8": 0, "P9": 1}, fifo_content=False,
        spec="USB low-speed SE0 classified by its length: EOP / keep-alive, bus reset (> 2.5 us), suspend after 3 ms "
             "without activity; rows on cells of two pins, repeat counts, hold slots that repeat forever.",
        readme="E0 watches D+ (ui_in[0]) and D- (ui_in[1]) of a low-speed USB bus. A short SE0 (EOP or keep-alive) "
               "pushes one RX word; an SE0 that lasts 2.52 us drives RESET (uo_out[1]) high until the SE0 ends; "
               "3.03 ms without any edge drives SUSPEND (uo_out[2]) high until the next edge. Checked by a separate "
               "decoder (scenlib/golden.py usb_se0, written from the USB 2.0 numbers 2.5 us and 3 ms), not by a "
               "checker in models/: none covers SE0 classes. The reset SE0 is 10 us and the resume K 20 us (shortened).",
    )
    sc.checks = lambda res: golden.usb_se0(res, "P8", "P9", "U1", "U2")
    return sc


def manchester_rx_1m():
    bit_rate = 1_000_000
    preamble, sfd, payload = b"\xaa", 0xAB, b"\xc3\x5a"
    stim = golden.manchester_stim(bit_rate, preamble, sfd, payload, t0=Fraction(5000))
    nclk = int((Fraction(5000) + 32 * 1000 + 5000) / T50)
    sc = Scenario(
        name="manchester_rx_1m", title="Manchester 1 Mbit/s receive with 0.75 T edge classification",
        clk_ns=T50, nclk=nclk, engines={0: "programs/manchester_rx_1m.pdl"}, in_sel={0: ["P8", "0", "0", "0"]},
        uo={"U0": "E0.0"}, ext={"P8": stim}, idle={"P8": 0},
        spec="Manchester receive at 1 Mbit/s, edges classified as mid-bit or boundary by the time since the last "
             "accepted edge (0.75 T); row time windows, SRAM slot table, 6-clock minimum slot.",
        readme="E0 receives one 32-bit Manchester frame (preamble 0xAA, SFD 0xAB, payload C3 5A) at 1 Mbit/s with a "
               "50 MHz clock (T = 50 clocks) from ui_in[0]. Every edge is classified by the time since the last "
               "accepted edge: from 36 clocks on it is a mid-bit edge (sample, restart the slot), earlier it is a "
               "bit-boundary edge (ignored); 76 quiet clocks end the frame and push the RX word. The reference Manchester checker "
               "model (check_frame, polarity inverted = IEEE 802.3) decodes the same stimulus.",
    )
    sc.checks = lambda res: golden.manchester_rx(res, "P8", bit_rate, preamble, sfd, payload, engine=0)
    return sc


def manchester_rx_10m_e2_40mhz():
    return _manch(40)


def manchester_rx_10m_e2_60mhz():
    return _manch(60)


def concurrent():
    """Concurrent: E0 UART receiver + E1 SPI target with the table lookup + E2 10 Mbit/s Manchester receiver + the
    bx_block running lut/crc8_glue.v, all at the same time on separate pins at 50 MHz."""
    baud = 115200
    frames = [0x1A5, 0x03C, 0x0C3, 0x100, 0x1FF]
    ev = uart_model.gen_uart([(v & 0xFF, bool(v >> 8)) for v in frames], data_bits=9, baud=baud, idle_ns=20000)
    uart_ev = golden.ev_from_uart_model(ev)
    cmds = [0x3C, 0xC2, 0x00, 0xFF]
    reply = [((c * 37) + 11) & 0xFF for c in range(256)]
    spi = golden.spi_stim(cmds, 250, t0=60000)                 # inside the first UART frames
    m_bits = (b"\xaa", 0xAB, b"\x5a\x96")
    man = golden.manchester_stim(10_000_000, m_bits[0], m_bits[1], m_bits[2], t0=Fraction(45000))
    t_last = max(t for t, _v in uart_ev)
    nclk = int((t_last + 11 * Fraction(10**9, baud) + 20000) / T50)
    sc = Scenario(
        name="concurrent", title="Concurrent: E0 UART 9-bit + E1 SPI (lookup) + E2 Manchester 10 Mbit/s + bx CRC-8",
        clk_ns=T50, nclk=nclk,
        engines={0: "programs/uart9_rx.pdl", 1: "programs/spi_target_lookup.pdl", 2: "programs/manchester_rx_10m_e2.pdl"},
        in_sel={0: ["P8", "0", "0", "0"], 1: ["P9", "P2", "P11", "0"], 2: ["P12", "0", "0", "0"]},
        uio={"P0": {"src": "E1.3", "oe": "eng"}, "P3": {"src": "BO6", "oe": "on"}, "P4": {"src": "BO7", "oe": "on"}},
        uo={"U%d" % i: "BO%d" % i for i in range(6)},
        bx={"files": ["lut/crc8_glue.v"], "top": "crc8_glue",
            "pinmap": {"in": {"din": "pi0", "stb": "pi2_rise"}, "out": {"crc[%d]" % i: "bo%d" % i for i in range(8)}}},
        ext={"P8": uart_ev, "P9": spi["cs"], "P2": spi["sclk"], "P11": spi["mosi"], "P12": man},
        idle={"P8": 1, "P9": 1, "P2": 0, "P11": 0, "P12": 0, "P0": 1},
        tx_init={1: [0xA5000000] * len(cmds)}, drain=1000,
        spec="Three engines and the bx_block at the same time on separate pins; E0 and E1 share the SRAM macro "
             "through the arbiter while E1 makes table lookups.",
        readme="Three engines run at once from one bitstream at 50 MHz: E0 receives five 9-bit UART frames on "
               "ui_in[0] (uart9_rx.pdl), E1 is the 4 MHz SPI target with the 256-entry reply lookup on ui_in[1..3] "
               "and uio[0] (spi_target_lookup.pdl, assembled for E1), E2 receives a 10 Mbit/s Manchester frame on "
               "ui_in[4] (manchester_rx_10m_e2.pdl, 5 clocks per bit at 50 MHz). The SPI and Manchester traffic falls "
               "inside the UART frames. Each part is checked with its reference checker as in the single scenarios. At the "
               "same time bx_block runs lut/crc8_glue.v: a CRC-8 (poly 0x07, init 0) over every MISO bit at each SCK "
               "rise (SCK moved to uio[2] because the bx rise nets exist only for pi0..7); crc[5:0] on uo_out[5:0], "
               "crc[7:6] on uio[4:3]; the check compares the final CRC with a separate bitwise CRC-8 of the MISO bytes.",
    )

    def chk(res):
        out = []
        for c in (golden.uart9_rx(res, "P8", baud, frames),
                  golden.spi_target(res, "P9", "P2", "P11", "P0", cmds, 0xA5, reply),
                  golden.manchester_rx(res, "P12", 10_000_000, m_bits[0], m_bits[1], m_bits[2], engine=2)):
            out += [x for x in c if not x[0].startswith("no words on other engines")]
        bad = [(e, "%08x" % w) for (e, w, _k) in res.fifo if e not in (0, 2)]
        out.append(("no RX words from E1", not bad, str(bad)))
        out += golden.crc8_bx(res, [b for c in cmds for b in (0xA5, reply[c])])
        return out
    sc.checks = chk
    return sc


def bridge_uart_to_spi():
    baud = 115200
    frames = [0x1A5, 0x03C, 0x0C3, 0x100, 0x1FF, 0x055]
    ev = uart_model.gen_uart([(v & 0xFF, bool(v >> 8)) for v in frames], data_bits=9, baud=baud, idle_ns=20000)
    uart_ev = golden.ev_from_uart_model(ev)
    t_last = max(t for t, _v in uart_ev)
    nclk = int((t_last + 11 * Fraction(10**9, baud) + 20000) / T50)
    sc = Scenario(
        name="bridge_uart_to_spi", title="Bridge: E0 UART 9-bit RX piped into E2 SPI controller TX, no host action",
        clk_ns=T50, nclk=nclk, engines={0: "programs/uart9_rx.pdl", 2: "programs/spi_controller_tx.pdl"},
        in_sel={0: ["P8", "0", "0", "0"], 2: ["0", "0", "0", "0"]},
        uo={"U1": "E2.0", "U2": "E2.1"}, uio={"P1": {"src": "E2.2", "oe": "eng"}},
        ext={"P8": uart_ev}, idle={"P8": 1, "P1": 1}, pipe_cfg=1 << 4, drain=0,
        spec="E0 UART receive streamed through pipe_cfg into the E2 TX FIFO with no host action during the run; a piped "
             "push also fills the own RX FIFO.",
        readme="E0 receives six 9-bit UART frames at 115200 baud on ui_in[0] (uart9_rx.pdl). pipe_cfg routes "
               "every E0 RX push into E2's TX FIFO; E2 (spi_controller_tx.pdl) is an SPI controller that sends "
               "each word as one 32-bit mode-0 transfer on uo_out[1] SCK, uo_out[2] MOSI and uio[1] CS_n (a uio pad "
               "with a pull-up, so CS_n is high before E2 drives it: a uo_out pin is 0 until the run). The host "
               "writes nothing after the run frame (no drain during the run). The reference UART checker decodes the input, "
               "the reference SPI checker decodes the output; the SPI words must be the RX words E0 makes for the frames. "
               "E0's own RX FIFO overflows after 4 words, as it must: a piped push also fills the own RX FIFO, and the host does not read.",
    )
    sc.checks = lambda res: golden.bridge_spi(res, "P1", "U1", "U2", baud, frames, "P8")
    return sc


def mil1553_rx():
    C, D = m1553_model.SYNC_CMD, m1553_model.SYNC_DATA
    cmd_rx = m1553_model.command_word(5, 0, 3, 3)           # RT 5, receive, subaddress 3, 3 data words
    cmd_tx = m1553_model.command_word(5, 1, 2, 2)           # RT 5, transmit, subaddress 2, 2 data words
    stat = m1553_model.status_word(5)
    bad_par = 1 ^ m1553_model.parity_bit(0xA5C3)
    bursts = [
        (0, [(C, cmd_rx), (D, 0x1234), (D, 0xFFFF), (D, 0x0000)]),      # controller to terminal
        (8000, [(C, stat)]),                                           # the terminal's status, 8 us response time
        (4000, [(C, cmd_tx)]),                                         # next message after the 4 us minimum gap
        (6000, [(C, stat), (D, 0xA5C3, bad_par), (D, 0x8001)]),        # status + 2 data words, one with wrong parity
        (5000, [(C, m1553_model.command_word(7, 0, 1, 1)),             # terminal to terminal: two command words
                (C, m1553_model.command_word(9, 1, 1, 1))]),           # with no gap
    ]
    expect = []
    for _gap, words in bursts:
        for w in words:
            expect.append((w[0], w[1], len(w) == 2))
    rxp, rxn = golden.mil1553_stim(bursts, t0=5000, dead_ns=40)
    t_last = max(t for t, _v in rxp + rxn)
    nclk = int((t_last + 6000) / T50)
    sc = Scenario(
        name="mil1553_rx", title="MIL-STD-1553B word receive on E0: sync type, 16 data bits, parity check",
        clk_ns=T50, nclk=nclk, engines={0: "programs/mil1553_rx.pdl"}, in_sel={0: ["P8", "P9", "0", "0"]},
        uo={"U0": "E0.2", "U1": "E0.3"}, ext={"P8": rxp, "P9": rxn}, idle={"P8": 0, "P9": 0}, drain=500,
        spec="MIL-STD-1553B receive at 1 Mbit/s on an SRAM engine: sync found by its length, word type from the sync "
             "polarity, 16 data bits, odd parity checked in the chip; words with no gap, the 4 us minimum gap between "
             "messages. Uses row time windows, two condition cells, the 1-bit LFSR as parity, an error output on a pad.",
        readme="E0 receives MIL-STD-1553B words at 1 Mbit/s with a 50 MHz clock from the two receiver outputs of a "
               "bus transceiver (RXP on ui_in[0], RXN on ui_in[1]; each is high 40 ns less than its half of the "
               "waveform, as a transceiver gives no output near the zero crossing). Five bursts, 11 words: a "
               "command word with 3 data words; a status word 8 us later; a command word after the 4 us minimum "
               "gap; a status word with 2 data words, the first with wrong parity; two command words with no gap. "
               "The chip pushes one RX word per word with right parity (bits 18:17 = 11 for a command or status "
               "sync, 00 for a data sync; bits 16:1 = data; bit 0 = the parity bit), pulses ERR (uo_out[1]) for the "
               "word with wrong parity and holds ACT (uo_out[0]) high inside every burst. The reference decoder "
               "(models/mil1553.py check_bus) decodes the same stimulus by sampling every half bit time.",
    )
    sc.checks = lambda res: golden.mil1553_rx(res, "P8", "P9", "U0", "U1", expect)
    return sc


def _manch_tx(mhz):
    T = Fraction(1000, mhz)
    bit_rate = 10_000_000
    preamble, sfd, payload = b"\xaa\xaa\xaa", 0xAB, b"\xde\xad\xbe\xef"      # 64 bits = 4 TX words
    words = golden.manchester_tx_words(preamble, sfd, payload)
    nclk = int((64 * 100 + 4000) / T)
    sc = Scenario(
        name="manchester_tx_10m_e0_%dmhz" % mhz, title="Manchester 10 Mbit/s transmit on E0 at %d MHz" % mhz,
        clk_ns=T, nclk=nclk, engines={0: "programs/manchester_tx_10m_e0_%dmhz.pdl" % mhz},
        in_sel={0: ["0", "0", "0", "0"]}, uo={"U0": "E0.0", "U1": "E0.1"}, tx_init={0: words},
        spec="10 Mbit/s Manchester transmit (IEEE 802.3 coding) on an SRAM engine as a differential pair, with the "
             "start-of-idle signal; TX FIFO pull with no gap between words, a 2- or 3-clock slot left by rows, the "
             "frame end taken from the empty FIFO.",
        readme="E0 (SRAM slot table) sends one 64-bit burst at 10 Mbit/s with a %d MHz clock (one half bit time = "
               "%d clocks) on TD+ (uo_out[0]) and TD- (uo_out[1]): preamble AA AA AA, start frame delimiter AB, "
               "payload DE AD BE EF in wire order, IEEE 802.3 Manchester coding (a 1 is low then high). The host "
               "writes the burst coded, one TX bit per half bit time, as 4 TX words (the depth of the TX FIFO); "
               "the engine sends them with no gap and ends with TD+ high for 300 ns (start of idle), then both "
               "outputs low. The reference Manchester checker (check_frame, polarity inverted = IEEE 802.3) decodes "
               "TD+; a second check compares both outputs with the ideal waveform on every clock. A whole Ethernet "
               "frame (at least 576 bits with preamble) is not shown: the TX FIFO holds 64 coded bits and this "
               "suite writes nothing during the run. Link pulses are not sent." % (mhz, mhz // 20),
    )
    sc.checks = lambda res: golden.manchester_tx(res, "U0", "U1", bit_rate, preamble, sfd, payload)
    return sc


def manchester_tx_10m_e0_40mhz():
    return _manch_tx(40)


def manchester_tx_10m_e0_60mhz():
    return _manch_tx(60)


SCENARIOS = {
    "uart9_multidrop": uart9_multidrop,
    "spi_target_lookup": spi_target_lookup,
    "onewire_target": onewire_target,
    "ws2812_forward": ws2812_forward,
    "usb_ls_se0": usb_ls_se0,
    "manchester_rx_1m": manchester_rx_1m,
    "manchester_rx_10m_e2_40mhz": manchester_rx_10m_e2_40mhz,
    "manchester_rx_10m_e2_60mhz": manchester_rx_10m_e2_60mhz,
    "concurrent": concurrent,
    "bridge_uart_to_spi": bridge_uart_to_spi,
    "mil1553_rx": mil1553_rx,
    "manchester_tx_10m_e0_40mhz": manchester_tx_10m_e0_40mhz,
    "manchester_tx_10m_e0_60mhz": manchester_tx_10m_e0_60mhz,
}
