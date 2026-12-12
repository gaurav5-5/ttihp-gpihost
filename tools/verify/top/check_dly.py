#!/usr/bin/env python3
"""check_dly.py: verify the hand-placed latch write-data hold-delay cells (`u_wdr_dly`), their connectivity, I/O pad
cell exclusion, and the SRAM macro instance (`RM_IHPSG13_1P_256x32_c2_bm_bist`) in a flattened Verilog netlist.

Supports both elaborated RTL netlists (`run_top_checks.sh`) and synthesis / post-route gate-level netlists (`.nl.v`
and power-pin `.pnl.v`):
  1. Exactly one `RM_IHPSG13_1P_256x32_c2_bm_bist` instance and zero `sg13cmos5l_IOPad*` instances.
  2. Exactly `--expect` (default 148) `u_wdr_dly` instances, every one mapped to `sg13cmos5l_dlygate4sd3_1`
     (ignoring unrelated hold-repair `dlygate4sd3_1` cells inserted elsewhere by the layout flow).
  3. On gate-level netlists (`sg13cmos5l_dfrbpq_*` and `sg13cmos5l_dlhq_*` present):
     - every `u_wdr_dly[k].A` traces upstream through 0..N non-inverting `buf_*`/`dlygate*`/`assign` hops to a
       matching `wdr_neg[k]` flip-flop `.Q` net;
     - every `u_wdr_dly[k].X` in every active stage traces downstream through 0..N `buf_*`/`dlygate*`/`assign` hops to
       at least one `sg13cmos5l_dlhq_*` latch `.D` pin (`--allow-unconnected-stage STAGE` exempts an omitted block);
     - zero `wdr_neg -> dlhq.D` paths bypass `u_wdr_dly`.
  4. On elaborated RTL netlists (behavioral `reg ... wdr_neg`, before standard-cell mapping):
     - every `u_wdr_dly[k].A` connects to a `wdr_neg[k]` signal and every `.X` output is connected.
  5. On elaborated RTL netlists, with `--latch-stage PREFIX=STAGE` (once per latch block): every latch whose name starts
     with PREFIX takes all its data bits from the `.X` outputs of the delay cells of stage STAGE, and from no other net
     (not the write data of another block, not the unstaged write data of the bridge). At least one latch must match
     each PREFIX. Simulation cannot see this: the stage only moves the write data in time, so a block wired to the
     wrong stage (or to none) writes the same words in RTL simulation and fails the hold check only after layout.

Usage: check_dly.py <netlist.v> [--expect N] [--allow-unconnected-stage STAGE ...] [--latch-stage PREFIX=STAGE ...]
"""
import argparse
import re
import sys

INST_RE = re.compile(r"\b([A-Za-z_][A-Za-z0-9_$]*)\s+(\\[^\s]+|[A-Za-z_][A-Za-z0-9_$]*)\s*\(([^;]*?)\)\s*;", re.S)
PORT_RE = re.compile(r"\.([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*([^)]+?)\s*\)")
ASSIGN_RE = re.compile(r"\bassign\s+(\\[^\s=]+|[A-Za-z0-9_$\[\].]+)\s*=\s*(\\[^\s;]+|[A-Za-z0-9_$\[\].]+)\s*;")
BIT_RE = re.compile(r"\[(\d+)\]\s*$")


def _strip_comments_and_attrs(txt):
    txt = re.sub(r"/\*.*?\*/", " ", txt, flags=re.S)
    txt = re.sub(r"\(\*.*?\*\)", " ", txt, flags=re.S)
    txt = re.sub(r"//[^\n]*", " ", txt)
    return txt


def _norm_net(raw):
    return raw.strip()


def _extract_stage(inst_name):
    parts = inst_name.lstrip("\\").split(".")
    for p in parts:
        if p.startswith("g_") and p != "g_neg":
            return p
    return "default"


LATCH_RE = re.compile(r"\bif\s*\(\s*(?:\\[^\s]+|[A-Za-z_][\w$.\[\]]*)\s*\)\s*(\\[^\s]+|[A-Za-z_][\w$.]*)\s*(?:\[[^\]]*\])?\s*=\s*([^;]+);")
TOKEN_RE = re.compile(r"(\\[^\s]+|[A-Za-z_][\w$]*)\s*(?:\[(\d+)(?::(\d+))?\])?|(\d+'[bBdDhHoO][0-9a-fA-F_xXzZ]+)")


def _bits_of(base, hi, lo, known):
    """Bits (base, k) of one token of a data expression. A token without a range is a scalar net or a whole bus."""
    if hi is None:
        bus = {b for b in known if b[0] == base and b[1] is not None}
        if bus:
            return bus
        return {(base, None)}
    top = int(hi)
    bottom = top
    if lo is not None:
        bottom = int(lo)
    return {(base, k) for k in range(min(top, bottom), max(top, bottom) + 1)}


def _bit_suffix(bit):
    if bit is None:
        return ""
    return "[%d]" % bit


def _net_bit(text):
    """(base, bit) of a net written as `\name [3]` or `name` in an instance connection."""
    m = re.match(r"(\\[^\s]+|[A-Za-z_][\w$.]*)\s*(?:\[(\d+)\])?\s*$", text.strip())
    if not m:
        return (text.strip(), None)
    if m.group(2) is None:
        return (m.group(1), None)
    return (m.group(1), int(m.group(2)))


def check_latch_sources(clean, stage_outputs, specs):
    """Errors and a summary of the data sources of the latches under each prefix. stage_outputs: stage -> set of
    (base, bit) of the .X nets of its delay cells. specs: list of (prefix, stage)."""
    errors = []
    parts = []
    all_known = set()
    for bits in stage_outputs.values():
        all_known |= bits
    for prefix, stage in specs:
        own = stage_outputs.get(stage, set())
        if not own:
            errors.append(f"latch prefix {prefix}: stage {stage} has no u_wdr_dly cell")
            continue
        count = 0
        wrong = []
        for lhs, rhs in LATCH_RE.findall(clean):
            if not lhs.lstrip("\\").startswith(prefix):
                continue
            count += 1
            bits = set()
            for m in TOKEN_RE.finditer(rhs):
                if m.group(4):
                    bits.add((m.group(4), None))
                else:
                    bits |= _bits_of(m.group(1), m.group(2), m.group(3), all_known)
            stray = bits - own
            if stray:
                names = sorted(b[0].strip() + _bit_suffix(b[1]) for b in stray)
                wrong.append((lhs.strip(), names[:2]))
        if count == 0:
            errors.append(f"latch prefix {prefix}: no latch found")
        elif wrong:
            errors.append(f"latch prefix {prefix}: {len(wrong)}/{count} latch(es) take data that is not from stage {stage}: {wrong[:2]}")
        parts.append(f"{count} {prefix} latches from {stage}")
    return errors, parts


def check_netlist(path, expect=148, allow_unconnected=(), latch_stages=()):
    allow_set = set(allow_unconnected)
    with open(path) as fh:
        clean = _strip_comments_and_attrs(fh.read())

    sram_count = 0
    iopad_cells = []
    total_dlygate = 0
    wdr_dly = []
    wdr_flops = {}
    has_stdcell_seq = False
    buf_rev = {}
    buf_fwd = {}
    dlhq_d_nets = set()

    for lhs, rhs in ASSIGN_RE.findall(clean):
        nl, nr = _norm_net(lhs), _norm_net(rhs)
        buf_rev[nl] = nr
        buf_fwd.setdefault(nr, []).append(nl)

    for m in INST_RE.finditer(clean):
        master, inst, body = m.group(1), m.group(2).strip(), m.group(3)
        if master in ("module", "primitive"):
            continue
        ports = {pm.group(1): _norm_net(pm.group(2)) for pm in PORT_RE.finditer(body)}

        if master == "RM_IHPSG13_1P_256x32_c2_bm_bist":
            sram_count += 1
        if master.startswith("sg13cmos5l_IOPad"):
            iopad_cells.append((master, inst))
        if master == "sg13cmos5l_dlygate4sd3_1":
            total_dlygate += 1

        if "u_wdr_dly" in inst:
            bm = BIT_RE.search(inst)
            bit = int(bm.group(1)) if bm else -1
            wdr_dly.append((master, inst, _extract_stage(inst), bit, ports.get("A", ""), ports.get("X", "")))
        elif master.startswith("sg13cmos5l_dfrbpq_"):
            has_stdcell_seq = True
            q = ports.get("Q", "")
            if "wdr_neg" in q:
                bm = BIT_RE.search(q)
                wdr_flops[q] = int(bm.group(1)) if bm else -1
        elif master.startswith("sg13cmos5l_dlhq_"):
            has_stdcell_seq = True
            d = ports.get("D", "")
            if d:
                dlhq_d_nets.add(d)
        elif master.startswith("sg13cmos5l_buf_") or master.startswith("sg13cmos5l_dlygate"):
            na, nx = ports.get("A", ""), ports.get("X", "")
            if na and nx:
                buf_rev[nx] = na
                buf_fwd.setdefault(na, []).append(nx)

    errors = []
    if sram_count != 1:
        errors.append(f"expected 1 RM_IHPSG13_1P_256x32_c2_bm_bist instance, got {sram_count}")
    if iopad_cells:
        errors.append(f"unexpected IOPad cell(s) in core netlist: {iopad_cells[:3]}")
    if len(wdr_dly) != expect:
        errors.append(f"expected {expect} u_wdr_dly instances, got {len(wdr_dly)}")

    wrong_master = [(inst, master) for master, inst, *_ in wdr_dly if master != "sg13cmos5l_dlygate4sd3_1"]
    if wrong_master:
        errors.append(f"{len(wrong_master)} u_wdr_dly instance(s) not sg13cmos5l_dlygate4sd3_1: {wrong_master[:3]}")

    def trace_root(net):
        seen = set()
        cur = net
        while cur and cur not in seen and cur in buf_rev:
            seen.add(cur)
            cur = buf_rev[cur]
        return cur

    def reaches_latch(net):
        if not net:
            return False
        seen, stack = {net}, [net]
        while stack:
            cur = stack.pop()
            if cur in dlhq_d_nets:
                return True
            for nxt in buf_fwd.get(cur, ()):
                if nxt not in seen:
                    seen.add(nxt)
                    stack.append(nxt)
        return False

    latch_summary = ""
    if has_stdcell_seq:
        if latch_stages:
            errors.append("--latch-stage needs an elaborated RTL netlist, not a netlist of library cells")
        bad_a = []
        bad_x_by_stage = {}
        stage_totals = {}
        for _master, inst, stage, bit, net_a, net_x in wdr_dly:
            stage_totals[stage] = stage_totals.get(stage, 0) + 1
            root = trace_root(net_a)
            if root not in wdr_flops or (bit != -1 and wdr_flops[root] != bit):
                bad_a.append((inst, net_a, root))
            if not reaches_latch(net_x):
                bad_x_by_stage.setdefault(stage, []).append((inst, net_x))

        if bad_a:
            errors.append(f"{len(bad_a)} u_wdr_dly .A pin(s) do not trace back to matching wdr_neg[k] flop: {bad_a[:3]}")

        for stage, missing in sorted(bad_x_by_stage.items()):
            if stage in allow_set and len(missing) == stage_totals[stage]:
                continue
            errors.append(
                f"stage {stage}: {len(missing)}/{stage_totals[stage]} u_wdr_dly .X output(s) do not reach any dlhq latch .D pin: {missing[:3]}"
            )

        bypasses = [q_net for q_net in wdr_flops if reaches_latch(q_net)]
        if bypasses:
            errors.append(f"{len(bypasses)} wdr_neg flop(s) reach a dlhq latch .D pin bypassing u_wdr_dly: {bypasses[:3]}")
    else:
        bad_rtl = []
        stage_outputs = {}
        for _master, _inst, stage, _bit, _net_a, net_x in wdr_dly:
            stage_outputs.setdefault(stage, set()).add(_net_bit(net_x))
        latch_errors, latch_parts = check_latch_sources(clean, stage_outputs, latch_stages)
        errors.extend(latch_errors)
        latch_summary = "; ".join(latch_parts)
        for _master, inst, _stage, bit, net_a, net_x in wdr_dly:
            root = trace_root(net_a)
            bm = BIT_RE.search(root)
            rbit = int(bm.group(1)) if bm else -1
            if "wdr_neg" not in root or (bit != -1 and rbit != bit) or not net_x:
                bad_rtl.append((inst, net_a, net_x))
        if bad_rtl:
            errors.append(f"{len(bad_rtl)} elaborated u_wdr_dly pin(s) malformed: {bad_rtl[:3]}")

    summary = (
        f"u_wdr_dly {len(wdr_dly)} (expected {expect}, total dlygate4sd3_1 {total_dlygate}), "
        f"RM_IHPSG13_1P_256x32_c2_bm_bist {sram_count} (expected 1), IOPad {len(iopad_cells)}"
    )
    if latch_summary:
        summary += ", " + latch_summary
    if errors:
        print(f"FAIL: {summary}; " + "; ".join(errors))
        return 1
    print(f"PASS: {summary}")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("netlist")
    ap.add_argument("--expect", type=int, default=148)
    ap.add_argument(
        "--allow-unconnected-stage",
        action="append",
        default=[],
        help="Stage name expected to have no latch loads when an optional block is omitted",
    )
    ap.add_argument(
        "--latch-stage",
        action="append",
        default=[],
        metavar="PREFIX=STAGE",
        help="Elaborated netlists: every latch whose name starts with PREFIX takes its data from the delay cells of STAGE",
    )
    args = ap.parse_args()
    specs = []
    for item in args.latch_stage:
        prefix, sep, stage = item.rpartition("=")
        if not sep or not prefix or not stage:
            ap.error("--latch-stage needs PREFIX=STAGE, got " + item)
        specs.append((prefix, stage))
    return check_netlist(args.netlist, expect=args.expect, allow_unconnected=args.allow_unconnected_stage,
                         latch_stages=specs)


if __name__ == "__main__":
    sys.exit(main())
