# SPDX-License-Identifier: Apache-2.0
# write_50mhz.py: 60 bytes at 115200 baud. The harness checks on the chip's pin that no pause is between them.
chip = gpihost.GPIHost(1_000_000)
chip.load(board.PROGRAMS + "uart.hex")
change_clock(chip, 50_000_000)
check("60 bytes sent and received", board.send_stream(chip, 60))
print("%d rounds repeated" % chip.retries)
chip.close()
