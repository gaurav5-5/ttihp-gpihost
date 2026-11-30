#!/usr/bin/env python3
"""wave_text.py: show signals of a VCD waveform file as text, for a terminal or a chat reply.

Usage:
  wave_text.py <file.vcd> --list [PATTERN]
  wave_text.py <file.vcd> -s SIGNAL[,SIGNAL...] [--from NS] [--to NS] [--width COLUMNS]
  wave_text.py <file.vcd> --edges SIGNAL [--from NS] [--to NS] [--max ROWS]

  --list          print the signals in the file (optionally only names containing PATTERN)
  -s, --signals   signals to draw; a name matches if the full hierarchical name ends with it
  --edges         print every change of one signal as a table of time and value
  --from, --to    time window in nanoseconds (default: the whole file)
  --width         number of text columns for the time axis (default 96)

Single-bit signals are drawn as a line of low and high levels; buses are drawn as hex
values with a bar at each change. Only the Python standard library is used.
"""
import argparse
import sys


UNIT_PS = {"s": 1e12, "ms": 1e9, "us": 1e6, "ns": 1e3, "ps": 1.0, "fs": 1e-3}


def read_header(handle):
    """Return (picoseconds per time unit, {id: [full names]}, {id: width})."""
    scale = 1.0
    scope = []
    names = {}
    widths = {}
    tokens = []
    for line in handle:
        tokens.extend(line.split())
        while "$end" in tokens:
            cut = tokens.index("$end")
            entry = tokens[:cut]
            tokens = tokens[cut + 1:]
            if not entry:
                continue
            key = entry[0]
            if key == "$timescale":
                text = "".join(entry[1:])
                digits = "".join(c for c in text if c.isdigit())
                unit = "".join(c for c in text if c.isalpha())
                scale = float(digits or "1") * UNIT_PS.get(unit, 1.0)
            elif key == "$scope":
                scope.append(entry[2])
            elif key == "$upscope":
                if scope:
                    scope.pop()
            elif key == "$var":
                ident = entry[3]
                widths[ident] = int(entry[2])
                names.setdefault(ident, []).append(".".join(scope + [entry[4]]))
            elif key == "$enddefinitions":
                return scale, names, widths
    return scale, names, widths


def read_changes(handle, scale, wanted):
    """Return ({id: [(time_ps, value string)]}, last time in ps)."""
    changes = {ident: [] for ident in wanted}
    now = 0.0
    for line in handle:
        line = line.strip()
        if not line:
            continue
        first = line[0]
        if first == "#":
            now = float(line[1:]) * scale
        elif first in "01xXzZ":
            ident = line[1:]
            if ident in changes:
                changes[ident].append((now, first.lower()))
        elif first in "bB":
            value, _, ident = line[1:].partition(" ")
            if ident in changes:
                changes[ident].append((now, value.lower()))
    return changes, now


def find(names, wanted):
    """Map each requested name to one identifier; exact name or a name ending in '.<name>'.

    Returns ([(full name, id)], [note lines about names that matched several signals]).
    """
    result = []
    notes = []
    for want in wanted:
        hits = [(full, ident) for ident, fulls in names.items() for full in fulls
                if full == want or full.endswith("." + want)]
        if not hits:
            sys.exit("wave_text.py: no signal matches '%s' (try --list)" % want)
        hits.sort(key=lambda h: (h[0].count("."), h[0]))
        # a testbench signal and the port it drives share a name: the shallowest one is shown
        if len(hits) > 1:
            others = ", ".join(h[0] for h in hits[1:4])
            notes.append((want, hits[0][0], hits[1][0]))
        result.append(hits[0])
    return result, notes


def short_labels(fulls):
    """Shortest trailing part of each hierarchical name that is unique among the rows."""
    labels = []
    for full in fulls:
        parts = full.split(".")
        take = 1
        while take < len(parts):
            label = ".".join(parts[-take:])
            same = [o for o in fulls if o != full and (o == label or o.endswith("." + label))]
            if not same:
                break
            take += 1
        labels.append(".".join(parts[-take:]))
    return labels


def show(value, width):
    """A value as the reader wants to see it: one character for a bit, hex for a bus."""
    if width == 1:
        return value
    if any(c in "xz" for c in value):
        return "x" if "x" in value else "z"
    return "%x" % int(value, 2)


def value_at(series, when):
    """Last value at or before 'when', or None before the first change."""
    current = None
    for stamp, value in series:
        if stamp > when:
            break
        current = value
    return current


def fmt_ns(picoseconds):
    text = "%.3f" % (picoseconds / 1000.0)
    return text.rstrip("0").rstrip(".")


def draw(label, series, width, start, stop, columns):
    step = (stop - start) / columns
    cells = []
    for col in range(columns):
        lo = start + col * step
        hi = lo + step
        inside = sum(1 for stamp, _ in series if lo < stamp < hi)
        cells.append((value_at(series, lo), inside))
    out = []
    if width == 1:
        for value, inside in cells:
            if inside > 1:
                out.append("▒")
            elif value == "1":
                out.append("█")
            elif value == "0":
                out.append("▁")
            elif value is None:
                out.append(" ")
            else:
                out.append("x")
    else:
        out = [" "] * columns
        col = 0
        while col < columns:
            value = cells[col][0]
            end = col
            while end + 1 < columns and cells[end + 1][0] == value:
                end += 1
            text = "" if value is None else show(value, width)
            if col > 0:
                out[col] = "|"
                room = end - col
                text = text[:room]
                out[col + 1:col + 1 + len(text)] = list(text)
            else:
                text = text[:end - col + 1]
                out[col:col + len(text)] = list(text)
            col = end + 1
    return "%s %s" % (label, "".join(out))


def axis(pad, start, stop, columns):
    line = [" "] * columns
    marks = [" "] * columns
    ticks = 6
    for tick in range(ticks):
        col = int(tick * columns / ticks)
        text = fmt_ns(start + (stop - start) * col / columns)
        marks[col] = "+"
        line[col:col + len(text)] = list(text[:columns - col])
    return ["%s %s" % (" " * pad, "".join(marks)), "%s %s  (ns)" % (" " * pad, "".join(line).rstrip())]


def main():
    parser = argparse.ArgumentParser(description="Show VCD signals as text.")
    parser.add_argument("vcd")
    parser.add_argument("--list", nargs="?", const="", metavar="PATTERN")
    parser.add_argument("-s", "--signals", default="")
    parser.add_argument("--edges", metavar="SIGNAL")
    parser.add_argument("--from", dest="start", type=float, metavar="NS")
    parser.add_argument("--to", dest="stop", type=float, metavar="NS")
    parser.add_argument("--width", type=int, default=96)
    parser.add_argument("--max", type=int, default=60)
    args = parser.parse_args()

    with open(args.vcd, "r", encoding="utf-8", errors="replace") as handle:
        scale, names, widths = read_header(handle)
        if args.list is not None:
            rows = sorted((full, widths[ident]) for ident, fulls in names.items() for full in fulls)
            for full, width in rows:
                if args.list in full:
                    print("%-4d %s" % (width, full))
            return 0
        wanted = [name for name in args.signals.split(",") if name]
        if args.edges:
            wanted = [args.edges]
        if not wanted:
            parser.error("give --list, -s SIGNALS or --edges SIGNAL")
        chosen, notes = find(names, wanted)
        changes, last = read_changes(handle, scale, {ident for _, ident in chosen})

    start = args.start * 1000.0 if args.start is not None else 0.0
    stop = args.stop * 1000.0 if args.stop is not None else last
    if stop <= start:
        sys.exit("wave_text.py: empty time window")

    if args.edges:
        full, ident = chosen[0]
        print("%s (%d bit)" % (full, widths[ident]))
        for note in notes:
            print("note: also exists as %s" % note[2])
        print("%12s  %s" % ("time (ns)", "value"))
        rows = [(stamp, value) for stamp, value in changes[ident] if start <= stamp <= stop]
        for stamp, value in rows[:args.max]:
            print("%12s  %s" % (fmt_ns(stamp), show(value, widths[ident])))
        if len(rows) > args.max:
            print("... %d more changes (raise --max or narrow the window)" % (len(rows) - args.max))
        return 0

    labels = short_labels([full for full, _ in chosen])
    pad = max(len(label) for label in labels)
    print("%s: %s ns to %s ns, one column = %s ns" % (
        args.vcd, fmt_ns(start), fmt_ns(stop), fmt_ns((stop - start) / args.width)))
    for line in axis(pad, start, stop, args.width):
        print(line)
    for label, (full, ident) in zip(labels, chosen):
        print(draw(label.rjust(pad), changes[ident], widths[ident], start, stop, args.width))
    print("legend: ▁ low, █ high, ▒ more than one change in a column, x unknown, | bus value changes")
    if notes:
        print("note: %s: the outermost signal of that name is shown (%s); the name also exists deeper (%s). "
              "Add the instance, as in dut.%s, for the inner one." % (
                  ", ".join(n[0] for n in notes), notes[0][1], notes[0][2], notes[0][0]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
