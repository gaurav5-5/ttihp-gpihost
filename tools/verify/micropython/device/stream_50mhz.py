# SPDX-License-Identifier: Apache-2.0
# stream_50mhz.py: 100 bytes at 115200 baud without a pause. The FIFO holds 4 words, so a slow loop loses some.
chip = gpihost.GPIHost(1_000_000)
chip.load(board.PROGRAMS + "uart.hex")
change_clock(chip, 50_000_000)
check("100 bytes in a row, none lost", board.receive_stream(chip, 100))
check("no overflow", not chip.status()["engines"][2]["rx_ovf"])
check("no answer was damaged", chip.retries == 0)
chip.close()
