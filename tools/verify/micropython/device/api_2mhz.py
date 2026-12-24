# SPDX-License-Identifier: Apache-2.0
# api_2mhz.py: errors, FIFO limits and repeated use, at a slow chip clock.
chip = gpihost.GPIHost(2_000_000)
check("reset leaves every block stopped", chip.status()["run"] == 0)

bad = bytearray(link.block_load_frame(link.ADDR_TX_PUSH, b"\x01\x02\x03\x04"))
bad[-1] ^= 1
check("a wrong checksum raises LinkError", raises(gpihost.LinkError, chip.send, bytes(bad)))
check("an unknown opcode raises LinkError", raises(gpihost.LinkError, chip.send, b"\x77"))
check("the link works after refused frames", chip.reg_read(0) == 4)
check("the driver refuses a new bit period", raises(ValueError, chip.reg_write, 0, 2))
check("the driver refuses an interrupt mask", raises(ValueError, chip.reg_write, 2, 1))
check("100 register reads", all(chip.reg_read(0) == 4 for _ in range(100)))

chip.reset()  # the refused load has already pushed its word: the chip writes words before it checks the CRC
check("a reset empties the FIFOs", chip.status()["engines"][0]["tx"] == 0)
check("four words fit", all(chip.push(0, 0x11111111 * n) for n in range(4)))
check("the fifth is refused", not chip.push(0, 5))
check("status counts four words", chip.status()["engines"][0]["tx"] == 4)
check("no word was lost", not chip.status()["engines"][0]["tx_ovf"])
check("an empty receive FIFO gives None", chip.pop(2) is None)
chip.close()
