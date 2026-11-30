#!/usr/bin/env python3
"""step_times.py: per-step wall-clock and peak memory of a LibreLane run directory.

Usage: step_times.py <working-copy> [run-tag (wokwi)] [--ref <other-run-dir>] [--top N]

Reads <working-copy>/runs/<run-tag>/NN-step/runtime.txt (falls back to the spread of
file modification times) and *.process_stats.json. With --ref, a second run directory
is shown alongside, matched by step name. Prints steps in flow order, then the N longest.
"""
import argparse
import glob
import json
import os
import re
import sys


def to_seconds(text):
    h, m, sec = text.strip().split(":")
    return int(h) * 3600 + int(m) * 60 + float(sec)


def mem_to_mb(text):
    m = re.match(r"([0-9.]+)\s*([KMG])iB", text)
    if not m:
        return None
    return float(m.group(1)) * {"K": 1 / 1024, "M": 1, "G": 1024}[m.group(2)]


def read_steps(run_dir):
    """Return a list of (index, name, seconds, peak_rss_mb, source) in flow order."""
    steps = []
    for d in sorted(glob.glob(os.path.join(run_dir, "[0-9][0-9]-*"))):
        index, name = os.path.basename(d).split("-", 1)
        runtime = os.path.join(d, "runtime.txt")
        if os.path.exists(runtime):
            seconds = to_seconds(open(runtime).read())
            source = "runtime.txt"
        else:
            times = [os.path.getmtime(os.path.join(root, f))
                     for root, _, files in os.walk(d) for f in files]
            seconds = max(times) - min(times) if times else 0.0
            source = "mtime (step unfinished)"
        peak = None
        for stats in glob.glob(os.path.join(d, "**", "*.process_stats.json"), recursive=True):
            rss = mem_to_mb(json.load(open(stats))["peak_resources"]["memory_rss"])
            if rss is not None and (peak is None or rss > peak):
                peak = rss
        steps.append((index, name, seconds, peak, source))
    return steps


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("work")
    ap.add_argument("tag", nargs="?", default="wokwi")
    ap.add_argument("--ref", help="reference run directory to compare against")
    ap.add_argument("--top", type=int, default=10)
    args = ap.parse_args()

    run_dir = os.path.join(args.work, "runs", args.tag)
    steps = read_steps(run_dir)
    if not steps:
        sys.exit(f"no step directories under {run_dir}")
    ref = {}
    if args.ref:
        for _, name, seconds, _, _ in read_steps(args.ref):
            ref.setdefault(name, seconds)

    def row(step):
        index, name, seconds, peak, source = step
        peak_txt = "-"
        if peak is not None:
            peak_txt = f"{peak:.0f}"
        ref_txt = "-"
        if name in ref:
            ref_txt = f"{ref[name]:.1f}"
        note = ""
        if source != "runtime.txt":
            note = "  [" + source + "]"
        return f"{index} {name:40s} {seconds:9.1f} {ref_txt:>9s} {peak_txt:>8s}{note}"

    header = f"{'##'} {'step':40s} {'seconds':>9s} {'ref s':>9s} {'peak MB':>8s}"
    print(header)
    for step in steps:
        print(row(step))
    total = sum(s[2] for s in steps)
    print(f"sum of step times: {total:.0f} s ({total / 60:.1f} min) over {len(steps)} steps")
    print(f"\n{args.top} longest steps")
    print(header)
    for step in sorted(steps, key=lambda s: -s[2])[:args.top]:
        print(row(step))


if __name__ == "__main__":
    main()
