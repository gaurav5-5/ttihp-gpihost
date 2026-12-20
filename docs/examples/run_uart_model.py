#!/usr/bin/env python3
"""run_uart_model.py FRAMES.hex : run the UART example on the Python model of the chip.

FRAMES.hex is the output of `python3 -m gpihost.cli pack docs/examples/uart.json`.
The script plays the host: it sends the frames, pushes three bytes into the E0
transmit FIFO, clocks the chip with O8 (uo_out[0]) wired to P8 (ui_in[0]), and
then reads the status word and the E2 receive FIFO, as a host would. Last, it
drives P8 itself with a glitch and with a frame whose stop bit is low.
It checks the TX pin with a decoder that knows nothing about the chip.
Run from the repository root. Exit status 0 when every check passes.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools"))
from gpihost import gpmodel  # noqa: E402

BIT = 434                    # clocks per bit: 31 slices of 14 clocks
SEND = [0x47, 0x50, 0x49]    # "GPI"
IDLE = 100                   # clocks the line idles before the host writes the bytes


def le32(b):
    return b[0] | (b[1] << 8) | (b[2] << 16) | (b[3] << 24)


def uart_decode(line, nbit):
    """Bytes of an 8N1, LSB-first line sampled once per clock; every bit is read in its middle."""
    out, i = [], 0
    while i < len(line) and line[i] != 1:        # the pin is 0 until the engine runs
        i += 1
    while True:
        while i < len(line) and line[i] == 1:    # idle or stop
            i += 1
        if i + 10 * nbit > len(line):
            return out
        mid = [line[i + k * nbit + nbit // 2] for k in range(10)]
        if mid[0] != 0 or mid[9] != 1:
            raise SystemExit("framing error in the byte that starts at clock %d: %s" % (i, mid))
        out.append(sum(mid[1 + j] << j for j in range(8)))
        i += 9 * nbit + nbit // 2


def main(path):
    with open(path) as fh:
        frames = [bytes.fromhex(line) for line in fh.read().split()]
    chip = gpmodel.GPIHostOracle(n_sram=1)       # this chip has one SRAM engine (E0)

    # 1. load and start: every frame must answer A5
    answers = [chip.apply_host_frame(f)[-1] for f in frames]
    print("%d frames sent, %d answered A5" % (len(frames), answers.count(gpmodel.RESP_OK)))

    # 2. let the line idle, then the host writes three bytes into the E0 transmit FIFO
    #    (word 0xE30, byte address 0x38C0). The wire from O8 to P8 carries the level the
    #    pin had after the last clock.
    wire, line, inv = 0, [], []

    def clock(n):
        nonlocal wire
        for _ in range(n):
            uo = chip.step(ui_in6=wire, uio_in=0)
            wire = uo & 1
            line.append(wire)
            inv.append((uo >> 1) & 1)

    clock(IDLE)
    for b in SEND:
        ans = chip.apply_host_frame(gpmodel.block_load_frame(0x38C0, bytes([b, 0, 0, 0])))
        assert ans[-1] == gpmodel.RESP_OK

    # 3. clock the chip until the three bytes are out, and decode the pin
    clock(len(SEND) * 10 * BIT + 2 * BIT)
    edges = [k for k in range(1, len(line)) if line[k] != line[k - 1]]
    print("O8 is high from clock %d; bytes pushed after clock %d; O8 changes at clocks %s ..." % (
        line.index(1), IDLE - 1, " ".join(str(k) for k in edges[:7])))
    got = uart_decode(line, BIT)
    print("decoded from O8:", " ".join("%02X" % b for b in got))
    if any(inv):                                 # only with uart_inv.json: O9 comes from the LUT block
        lag = [d for d in range(8) if all(inv[k] == 1 - line[k - d] for k in range(IDLE, len(line)))]
        print("O9 is the inverse of O8, %s clock(s) later" % (lag[0] if lag else "?"))

    # 4. read back as a host: status first, then head and pop, at most as many words as the status showed
    def exchange(what, frame):
        ans = chip.apply_host_frame(frame)
        print("  %-22s host sends %-14s chip answers %s" % (what, frame.hex(), ans.hex()))
        return ans

    print("read back:")
    status = le32(exchange("status word 0xE50", gpmodel.block_read_frame(0x3940, 4)))
    st = gpmodel.decode_e50_status(status)
    print("status 0xE50 = %08X: run_ctrl=%X, E0 tx_cnt=%d, E2 rx_cnt=%d" % (
        status, st["run_ctrl"], st["engines"][0]["tx_cnt"], st["engines"][2]["rx_cnt"]))
    words = []
    for _ in range(st["engines"][2]["rx_cnt"]):
        words.append(le32(exchange("E2 RX head 0xE42", gpmodel.block_read_frame(0x3908, 4))))
        assert exchange("pop E2 (reg 0x05)", gpmodel.reg_write_frame(0x05, 0x04))[-1] == gpmodel.RESP_OK
    rx = [w >> 24 for w in words]
    print("E2 RX FIFO words:", " ".join("%08X" % w for w in words))
    print("received bytes  :", " ".join("%02X" % b for b in rx))
    after = gpmodel.decode_e50_status(le32(chip.apply_host_frame(gpmodel.block_read_frame(0x3940, 4))))
    print("after the pops  : E2 rx_cnt=%d, rx_ovf=%d" % (after["engines"][2]["rx_cnt"], after["engines"][2]["rx_ovf"]))

    # 5. bad input. The script now drives P8 itself: a 2 us low pulse (a glitch, not a start bit),
    #    then a frame of ten low bit times, so that the stop bit is low (a framing error).
    def drive(level, n):
        for _ in range(n):
            chip.step(ui_in6=level, uio_in=0)

    def e2_state():
        tele = le32(chip.apply_host_frame(gpmodel.block_read_frame(0x3950, 4)))   # word 0xE54: fail, flag0, LFSR
        stat = gpmodel.decode_e50_status(le32(chip.apply_host_frame(gpmodel.block_read_frame(0x3940, 4))))
        return stat["engines"][2]["rx_cnt"], (tele >> 16) & 1

    drive(1, 2 * BIT)
    drive(0, 100)
    drive(1, 12 * BIT)
    glitch = e2_state()
    print("after a 100-clock low pulse : E2 rx_cnt=%d, flag0=%d" % glitch)
    drive(0, 10 * BIT)
    drive(1, 2 * BIT)
    bad = e2_state()
    print("after a frame with stop low : E2 rx_cnt=%d, flag0=%d" % bad)

    ok = (answers.count(gpmodel.RESP_OK) == len(frames) and got == SEND and rx == SEND
          and glitch == (0, 0) and bad == (0, 1))
    print("uart example on the model: %s" % ("ok" if ok else "FAILED"))
    return 0 if ok else 1


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: run_uart_model.py FRAMES.hex")
    sys.exit(main(sys.argv[1]))
