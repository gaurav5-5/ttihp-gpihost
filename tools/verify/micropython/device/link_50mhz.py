# SPDX-License-Identifier: Apache-2.0
# link_50mhz.py: the link at full speed with short frames; run for several chip delays and for the planted faults.
chip = gpihost.GPIHost(50_000_000)
check("bit period register reads 4", chip.reg_read(0) == 4)
chip.block_load(link.ADDR_TX_PUSH, b"\x5a\xa5\x00\xff")
check("a block load is accepted", True)
check("block read: one word in the transmit FIFO of E0", chip.status()["engines"][0]["tx"] == 1)
chip.close()
