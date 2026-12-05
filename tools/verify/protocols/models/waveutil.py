"""Shared waveform utilities for the protocol reference models.

Time base: integer nanoseconds everywhere. Fractions are used internally
where rounding matters (baud rates, clock halves); emitted event times are
rounded half-up to integer ns via rnd().

Event format: list of (t_ns: int, pin: str, value: int), value 0/1.
Event lists need not be sorted; consumers sort. Merging keeps events with
equal (t, pin) - last writer wins per merge order, so merge_events lists
them left to right.
"""

from bisect import bisect_right
from fractions import Fraction

Event = tuple  # (t_ns:int, pin:str, value:int)


def rnd(fr):
    """Round a Fraction/int/float number of ns to int ns, half up."""
    if not isinstance(fr, Fraction):
        fr = Fraction(fr).limit_denominator(10**12) if isinstance(fr, float) else Fraction(fr)
    return int(fr + Fraction(1, 2))


def frac(x):
    """Coerce int/float/str/Fraction to Fraction exactly (floats via str)."""
    if isinstance(x, Fraction):
        return x
    if isinstance(x, float):
        return Fraction(str(x))
    return Fraction(x)


def sort_events(events):
    return sorted(events, key=lambda e: (e[0], e[1]))


def merge_events(*event_lists):
    """Merge event lists into one time-sorted list."""
    out = []
    for ev in event_lists:
        out.extend(ev)
    return sort_events(out)


def pin_events(events, pin):
    return [(t, v) for (t, p, v) in sort_events(events) if p == pin]


def slice_events(events, t0, t1):
    """Return events in [t0, t1) with the value at t0 injected at t0.

    Each pin present in `events` gets one event at t0 carrying its value at
    t0 (default 1 if the pin never changed before t0), followed by the real
    transitions strictly inside (t0, t1).
    """
    evs = sort_events(events)
    pins = sorted({p for _, p, _ in evs})
    out = []
    for pin in pins:
        val = 1
        for t, p, v in evs:
            if t >= t0:
                break
            if p == pin:
                val = v
        out.append((t0, pin, val))
    for t, p, v in evs:
        if t0 < t < t1:
            out.append((t, p, v))
    return sort_events(out)


class Sampler:
    """Pin-sample view over an event list.

    value_at(pin, t): level in force at time t (defaults: per-pin default,
    falling back to `default`, default 1 = idle-high assumption for the
    single-ended open-drain/push-pull lines used here).
    edges(pin, t0, t1): [(t, new_value)] for transitions in [t0, t1].
    """

    def __init__(self, events, defaults=None, default=1):
        self._by_pin = {}
        for t, pin, v in events:
            self._by_pin.setdefault(pin, []).append((int(t), int(v)))
        for pin in self._by_pin:
            self._by_pin[pin].sort()
            # collapse duplicate (t) writes keeping last
            collapsed = []
            for t, v in self._by_pin[pin]:
                if collapsed and collapsed[-1][0] == t:
                    collapsed[-1] = (t, v)
                else:
                    collapsed.append((t, v))
            self._by_pin[pin] = collapsed
        self.defaults = dict(defaults or {})
        self.default = default
        self.pins = sorted(self._by_pin)
        times = [t for pin in self._by_pin for t, _ in self._by_pin[pin]]
        self.t_end = max(times) if times else 0

    def value_at(self, pin, t):
        t = int(t)
        evs = self._by_pin.get(pin)
        if not evs:
            return self.defaults.get(pin, self.default)
        times = [e[0] for e in evs]
        i = bisect_right(times, t) - 1
        if i < 0:
            return self.defaults.get(pin, self.default)
        return evs[i][1]

    def edges(self, pin, t0=0, t1=None):
        if t1 is None:
            t1 = self.t_end + 1
        return [(t, v) for t, v in self._by_pin.get(pin, []) if t0 <= t < t1]

    def last_change_before(self, pin, t, default=None):
        """Time of last transition of pin strictly before t, or None."""
        evs = self._by_pin.get(pin)
        if not evs:
            return default
        times = [e[0] for e in evs]
        i = bisect_right(times, t - 1) - 1
        return evs[i][0] if i >= 0 else default

    def next_change_at_or_after(self, pin, t):
        evs = self._by_pin.get(pin)
        if not evs:
            return None
        times = [e[0] for e in evs]
        i = bisect_right(times, t - 1)
        return evs[i][0] if i < len(evs) else None


def events_from_callable(fn, pins, t_end_ns, t_start=0, step=1, defaults=None):
    """Reconstruct an event list from fn(pin, t_ns)->0/1 by dense sampling.

    O(t_end/step * len(pins)); intended for slow checkers/tests, not for
    long simulation. `step` should be <= the smallest feature you care about.
    """
    out = []
    for pin in pins:
        prev = None
        for t in range(t_start, t_end_ns + 1, step):
            v = int(fn(pin, t))
            if prev is None:
                if defaults and pin in defaults and defaults[pin] == v:
                    prev = v
                    continue
                out.append((t, pin, v))
                prev = v
            elif v != prev:
                out.append((t, pin, v))
                prev = v
    return sort_events(out)


def as_sampler(src, defaults=None, default=1, t_end_ns=None, pins=None):
    """Accept an event list, a Sampler, or a callable fn(pin, t_ns)."""
    if isinstance(src, Sampler):
        return src
    if callable(src):
        if t_end_ns is None:
            raise ValueError("t_end_ns is required when src is a callable")
        if not pins:
            raise ValueError("pins are required when src is a callable")
        return Sampler(events_from_callable(src, pins, t_end_ns, defaults=defaults),
                       defaults=defaults, default=default)
    return Sampler(src, defaults=defaults, default=default)


def write_vcd(path, events, pins=None, initial=None, timescale="1ns", top="top"):
    """Minimal VCD writer. `initial`: {pin: 0/1}; missing pins start at 'x'."""
    evs = sort_events(events)
    if pins is None:
        pins = sorted({p for _, p, _ in evs})
    initial = dict(initial or {})
    ids = {}
    chars = "!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ" \
            "abcdefghijklmnopqrstuvwxyz[\\]^_`{|}~"
    for i, pin in enumerate(pins):
        ids[pin] = chars[i % len(chars)]
    with open(path, "w") as f:
        f.write("$date\n  wave.py\n$end\n")
        f.write("$version\n  protemu-models\n$end\n")
        f.write(f"$timescale {timescale} $end\n")
        f.write(f"$scope module {top} $end\n")
        for pin in pins:
            f.write(f"$var wire 1 {ids[pin]} {pin} $end\n")
        f.write("$upscope $end\n$enddefinitions $end\n")
        f.write("#0\n")
        for pin in pins:
            v = initial.get(pin, None)
            f.write(f"{v if v in (0, 1) else 'x'}{ids[pin]}\n")
        cur_t = 0
        for t, pin, v in evs:
            if t != cur_t:
                f.write(f"#{int(t)}\n")
                cur_t = t
            f.write(f"{int(v)}{ids[pin]}\n")
