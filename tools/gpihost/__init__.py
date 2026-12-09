"""GPIHost unified Python toolchain & reference oracle."""
import importlib

__all__ = ["gpasm", "bxmap", "gpmodel"]


def __getattr__(name):
    if name in __all__:
        mod = importlib.import_module("." + name, __name__)
        globals()[name] = mod
        return mod
    raise AttributeError("module %r has no attribute %r" % (__name__, name))
