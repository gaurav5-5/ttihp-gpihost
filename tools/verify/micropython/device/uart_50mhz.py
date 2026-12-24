# SPDX-License-Identifier: Apache-2.0
# uart_50mhz.py: the UART check of the package at full speed, 115200 baud, with one byte.
chip = gpihost.GPIHost(50_000_000)
check("UART at 50 MHz", board.check_uart(chip, b"G"))
chip.close()
