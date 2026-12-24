# SPDX-License-Identifier: Apache-2.0
# common.py: put before every test of this directory by emulate.mjs. The tests run on the (emulated) board.
import examples.tt_um_gaurav5_5_gpihost as gpihost
from examples.tt_um_gaurav5_5_gpihost import gpihost_link as link
from examples.tt_um_gaurav5_5_gpihost import tt_um_gaurav5_5_gpihost as board

failed = 0


def check(name, ok):
    global failed
    if ok:
        print("PASS", name)
    else:
        print("FAIL", name)
        failed += 1


def raises(kind, fn, *args):
    try:
        fn(*args)
    except kind:
        return True
    return False


def change_clock(chip, chip_hz):
    """Another chip clock without a reset: the chip keeps its program. Loading at a slow clock saves emulation time."""
    chip._stop_clock()
    link._set_system_clock(chip_hz)
    chip.chip_hz = chip_hz
    chip._start_clock()


def finish():
    if failed:
        print("DEVICE RESULT: FAIL")
    else:
        print("DEVICE RESULT: PASS")

