"""Shared helpers for the protocol reference models.

Time base: integer nanoseconds.
A "waveform" is a dict mapping pin name -> list of (t_ns, level) events,
level in {0, 1}. Events must be time-ordered and nonredundant.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple

Event = Tuple[int, int]
Waveform = Dict[str, List[Event]]

MICROSECOND = 1_000
MILLISECOND = 1_000_000


@dataclass
class CheckResult:
    ok: bool
    errors: List[str] = field(default_factory=list)
    decoded: dict = field(default_factory=dict)

    def __bool__(self) -> bool:
        return self.ok


def edges(events: List[Event]):
    """Yield (t_ns, old_level, new_level) for every toggle."""
    for (t0, v0), (t1, v1) in zip(events, events[1:]):
        if v0 != v1:
            yield t1, v0, v1


def level_at(events: List[Event], t: int) -> Optional[int]:
    """Level of the pin at time t (last event at or before t). None if none."""
    lo, hi, ans = 0, len(events) - 1, None
    while lo <= hi:
        mid = (lo + hi) // 2
        if events[mid][0] <= t:
            ans = events[mid][1]
            lo = mid + 1
        else:
            hi = mid - 1
    return ans


def write_vcd(path: str, wave: Waveform, timescale: str = "1ns") -> None:
    """Tiny dependency-free VCD writer. Deterministic output."""
    pins = sorted(wave)
    ids = {p: chr(33 + i) for i, p in enumerate(pins)}  # '!', '"', ...
    # Build per-timestamp change list.
    timeline: Dict[int, List[Tuple[str, int]]] = {}
    for p in pins:
        for t, v in wave[p]:
            timeline.setdefault(t, []).append((p, v))
    with open(path, "w") as f:
        f.write("$date\n  0\n$end\n$version\n  protemu-models\n$end\n")
        f.write(f"$timescale\n  {timescale}\n$end\n")
        f.write("$scope module top $end\n")
        for p in pins:
            f.write(f"$var wire 1 {ids[p]} {p} $end\n")
        f.write("$upscope $end\n$enddefinitions $end\n")
        t0 = min(timeline) if timeline else 0
        # initial dump = levels after applying all events at t0
        init = {}
        for p in pins:
            v = wave[p][0][1] if wave[p] else 1
            for t, nv in wave[p]:
                if t == t0:
                    v = nv
            init[p] = v
        f.write(f"#{t0}\n$dumpvars\n")
        for p in pins:
            f.write(f"{init[p]}{ids[p]}\n")
        f.write("$end\n")
        for t in sorted(timeline):
            if t == t0:
                continue
            f.write(f"#{t}\n")
            for p, v in timeline[t]:
                f.write(f"{v}{ids[p]}\n")
