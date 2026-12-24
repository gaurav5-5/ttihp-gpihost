# SPDX-License-Identifier: Apache-2.0
# record_1mhz.py: files, time-outs and lost data, at a slow chip clock (UART at 2304 baud).
import time

chip = gpihost.GPIHost(1_000_000)
chip.load(board.PROGRAMS + "uart.hex")
sent = bytes(board.stream_bytes(12))


def through(function):
    """Let receive_stream send its bytes, but receive them with another function."""

    def once(*args, **kw):
        del chip.read  # the function itself needs the real one
        return function(*args, **kw)

    chip.read = once
    return board.receive_stream(chip, 12)


def recorded(n, start, **kw):
    count = chip.record("/rx.bin", n + 5, timeout_ms=30, start=start)  # asks for more than there is
    with open("/rx.bin", "rb") as fh:
        data = fh.read()
    check("record returns the number of bytes", count == len(data))
    return data


def too_late(n, start, **kw):
    start()
    time.sleep_ms(80)
    return chip.read(n, timeout_ms=30)


check("record: the file holds the 12 bytes, and a time-out ends it", through(recorded))
check("nothing more to read", chip.read(5, timeout_ms=10) == b"")
check("read needs a count", raises(ValueError, chip.read, 0))

lost = None
try:
    through(too_late)
except gpihost.LostData as exc:
    lost = exc.data
check("a late reader gets LostData with the 4 bytes of the FIFO", lost == sent[:4])
chip.close()
