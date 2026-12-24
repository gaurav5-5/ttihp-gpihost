# SPDX-License-Identifier: Apache-2.0
# noise_50mhz.py: run with --fault noise. Damaged answers are found by their CRC and read again: no byte is wrong.
chip = gpihost.GPIHost(1_000_000)
chip.load(board.PROGRAMS + "uart.hex")
change_clock(chip, 50_000_000)
check("60 bytes in a row are right", board.receive_stream(chip, 60))
print("%d rounds repeated" % chip.retries)
check("answers were damaged", chip.retries >= 5)
chip.close()
