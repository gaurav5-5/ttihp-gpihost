# SPDX-License-Identifier: Apache-2.0
# write_1mhz.py: a full FIFO, words of 32 bits, and frames that the chip refuses, at a slow chip clock.
chip = gpihost.GPIHost(1_000_000)
check("nothing to write", chip.write(b"") == 0)
check("stopped engine: 4 of 9 bytes go in", chip.write(bytes(9), timeout_ms=5) == 4)
check("a full FIFO takes no more", chip.write_words([1], timeout_ms=5) == 0 and not chip.push(0, 1))
status = chip.status()["engines"]
check("no overflow", status[0]["tx"] == 4 and not status[0]["tx_ovf"])
check("nothing went to E2", status[2]["tx"] == 0)
check("E2 has its own FIFO", chip.write_words([1, 2, 3], engine=2) == 3 and chip.status()["engines"][2]["tx"] == 3)

# A FIFO of the chip feeds another one through pipe_cfg, so words pass through without an engine: TX2 takes from RX0.
# That makes TX2 refuse the host.
chip.reset()
chip.block_load(0x3884, (1 << 20).to_bytes(4, "little"))
check("a FIFO that another engine feeds raises LinkError", raises(gpihost.LinkError, chip.write_words, [1], 2))

# A push whose checksum is wrong: the chip has the word already, so the driver reports it and does not send it again.
chip.reset()
ctx = chip._push_contexts[0][0]
ctx[link._C_HEAD_CRC] ^= 1
check("a refused push raises LinkError", raises(gpihost.LinkError, chip.write, b"abc"))
check("and is not repeated", chip.status()["engines"][0]["tx"] == 1)
ctx[link._C_HEAD_CRC] ^= 1
check("the next one works", chip.write(b"abc") == 3 and chip.status()["engines"][0]["tx"] == 4)
chip.close()
