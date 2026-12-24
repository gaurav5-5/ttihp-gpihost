# SPDX-License-Identifier: Apache-2.0
# toggle_50mhz.py: the toggle check of the package at full speed.
chip = gpihost.GPIHost(50_000_000)
check("toggle at 50 MHz", board.check_toggle(chip))
chip.close()
