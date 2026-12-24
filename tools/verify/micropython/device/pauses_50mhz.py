# SPDX-License-Identifier: Apache-2.0
# pauses_50mhz.py: the bytes of write_50mhz.py one by one, too slowly. The harness must see the pauses.
import time

chip = gpihost.GPIHost(1_000_000)
chip.load(board.PROGRAMS + "uart.hex")
change_clock(chip, 50_000_000)
for k in range(8):
    chip.push(0, 64 + k)
    time.sleep_us(150)
time.sleep_ms(1)
chip.close()
