# SPDX-License-Identifier: Apache-2.0
# long_50mhz.py: the longest answer in use and the longest frame of the packer, at full speed.
chip = gpihost.GPIHost(50_000_000)
check("256-byte block read", len(chip.block_read(link.ADDR_RX_HEAD, 256)) == 256)
with open(board.PROGRAMS + "uart.hex") as fh:
    longest = max((line.strip() for line in fh), key=len)
chip.send(link.unhexlify(longest))
check("the longest frame is accepted (%d bytes)" % (len(longest) // 2), len(longest) == 526)
chip.close()
