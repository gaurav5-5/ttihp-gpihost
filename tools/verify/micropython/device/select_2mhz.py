# SPDX-License-Identifier: Apache-2.0
# select_2mhz.py: open_chip() with a stand-in for the Tiny Tapeout SDK, which answers as SDK v3.1.3 does.
import sys


class Design:
    danger_level_str = "safe"
    enabled = False

    def enable(self, force=False):
        self.enabled = force or self.danger_level_str == "safe"
        return self.enabled


class Shuttle:
    projects = {board.PROJECT: Design()}

    def has(self, name):
        return name in self.projects

    def get(self, name):
        return self.projects[name]


class Pins:
    value = 255


class DemoBoard:
    board = None

    @classmethod
    def get(cls):
        return cls.board

    def __init__(self):
        self.shuttle = Shuttle()
        self.uio_oe_pico = Pins()
        self.mode = None
        self.clock_stopped = False

    def clock_project_stop(self):
        self.clock_stopped = True


class RPMode:
    ASIC_RP_CONTROL = 1


class Module:
    pass


sdk = Module()
sdk.DemoBoard = DemoBoard
sdk.RPMode = RPMode
package = Module()
package.demoboard = sdk
sys.modules["ttboard"] = package
sys.modules["ttboard.demoboard"] = sdk


def refusal(**options):
    DemoBoard.board = DemoBoard()
    try:
        gpihost.open_chip(2_000_000, **options).close()
    except RuntimeError as exc:
        print(exc)
        return str(exc)
    return ""


design = Shuttle.projects[board.PROJECT]
check("a safe project opens", refusal() == "" and design.enabled)
tt = DemoBoard.board
check("the SDK's clock is off and its uio pins are inputs", tt.clock_stopped and tt.uio_oe_pico.value == 0)
check("the SDK leaves the outputs to the chip", tt.mode == RPMode.ASIC_RP_CONTROL)

design.danger_level_str = "unknown"
text = refusal()
check("a refused project raises an error with its danger level", "did not enable" in text and "unknown" in text)
check("and the board stays as it was", DemoBoard.board.mode is None and not design.enabled)
check("force=True enables it", refusal(force=True) == "" and design.enabled and DemoBoard.board.clock_stopped)

del Shuttle.projects[board.PROJECT]
check("a chip without the project raises an error, forced or not", "does not contain" in refusal(force=True))
