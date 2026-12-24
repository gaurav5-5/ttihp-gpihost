# SPDX-License-Identifier: Apache-2.0
# pins_1mhz.py: record_pins while E0 sends a byte, then decode the byte from the .vcd file.
chip = gpihost.GPIHost(1_000_000)
chip.load(board.PROGRAMS + "uart.hex")
rate = chip.record_pins("/pins.vcd", 2500, 100_000, start=lambda: chip.push(0, 0x47))
check("sample rate", abs(rate - 100_000) < 100)

names = {}
changes = []  # (time in ns, level) of uo_out0
now = 0
with open("/pins.vcd") as fh:
    for line in fh:
        line = line.strip()
        if line.startswith("$var"):
            names[line.split()[3]] = line.split()[4]
        elif line.startswith("#"):
            now = int(line[1:])
        elif line and line[0] in "01" and names[line[1:]] == "uo_out0":
            changes.append((now, int(line[0])))
check("20 protocol pins", len(names) == 20)
check("the file covers the whole time", abs(now - 25_000_000) < 25_000)


def level(t):
    value = None
    for at, new in changes:
        if at <= t:
            value = new
    return value


falls = [at for at, new in changes if new == 0 and at > 0]
bit = 434_000  # ns at a chip clock of 1 MHz
got = [level(falls[0] + bit // 2 + k * bit) for k in range(10)]
check("start bit, 0x47, stop bit in the file", got == [0, 1, 1, 1, 0, 0, 0, 1, 0, 1])
chip.close()
