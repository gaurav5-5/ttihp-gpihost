#!/usr/bin/env python3
"""cli.py: Unified command-line interface for GPIHost toolchain (`python3 -m gpihost.cli`)."""
import argparse
import json
import os
import sys
from . import gpasm, bxmap, gpmodel


def _run(argv=None):
    ap = argparse.ArgumentParser(prog="gpihost", description="GPIHost unified compiler & bitstream packer")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_asm = sub.add_parser("asm", help="Assemble a .pdl/.tbl file for E0, E1, or E2")
    p_asm.add_argument("src")
    p_asm.add_argument("-o", "--out", required=True)
    p_asm.add_argument("-e", "--engine", type=int, default=0, choices=(0, 1, 2))
    p_asm.add_argument("--sa", type=int, default=None)
    p_asm.add_argument("--minslot", type=int, default=None)
    p_asm.add_argument("--dual-sram", action="store_true", help="Enforce MINSLOT=7 for concurrent E0+E1 SRAM operation")
    p_asm.add_argument("--sparse", action="store_true", help="Emit only explicitly written words")

    p_bx = sub.add_parser("bxmap", help="Compile Verilog glue onto bx_block arch.json")
    p_bx.add_argument("--arch", default=gpmodel.DEFAULT_ARCH)
    p_bx.add_argument("--top", required=True)
    p_bx.add_argument("--pins", required=True)
    p_bx.add_argument("-o", "--out", required=True)
    p_bx.add_argument("--peer", default="0")
    p_bx.add_argument("--sparse", action="store_true", help="Emit only explicitly written words")
    p_bx.add_argument("files", nargs="+")

    p_pack = sub.add_parser("pack", help="Pack JSON scenario manifest into hex host frames")
    p_pack.add_argument("manifest", help="JSON manifest specifying e0/e1/e2 .pdl paths, bx, pinmat, run_mask")
    p_pack.add_argument("-o", "--out", required=True, help="Output file (one hex frame per line)")

    args = ap.parse_args(argv)
    if args.cmd == "asm":
        with open(args.src) as fh:
            wmap = gpasm.assemble(
                fh.read(),
                engine_id=args.engine,
                sa=args.sa,
                minslot=args.minslot,
                base_dir=os.path.dirname(os.path.abspath(args.src)),
                full_image=not args.sparse,
                dual_sram=args.dual_sram,
            )
        with open(args.out, "w") as fh:
            for a in sorted(wmap):
                fh.write("%04X%08X\n" % (a, wmap[a]))
        return 0

    if args.cmd == "bxmap":
        pm = bxmap.parse_pins(args.pins)
        wmap = bxmap.compile_verilog(
            args.files,
            args.top,
            pm,
            args.arch,
            peer_sel=int(args.peer, 0),
            full_image=not args.sparse,
        )
        with open(args.out, "w") as fh:
            for a in sorted(wmap):
                fh.write("%04X%08X\n" % (a, wmap[a]))
        return 0

    if args.cmd == "pack":
        base = os.path.dirname(os.path.abspath(args.manifest))
        with open(args.manifest) as fh:
            m = json.load(fh)
        dual = bool(m.get("e0") and m.get("e1"))
        eng_maps = {}
        for idx, key in enumerate(("e0", "e1", "e2")):
            if key in m and m[key]:
                p = m[key] if os.path.isabs(m[key]) else os.path.join(base, m[key])
                with open(p) as ef:
                    eng_maps[key] = gpasm.assemble(
                        ef.read(),
                        engine_id=idx,
                        base_dir=os.path.dirname(p),
                        dual_sram=(dual and idx in (0, 1)),
                    )
        bx_map = None
        if m.get("bx"):
            bx_cfg = m["bx"]
            vfiles = [f if os.path.isabs(f) else os.path.join(base, f) for f in bx_cfg["files"]]
            arch_p = bx_cfg.get("arch", gpmodel.DEFAULT_ARCH)
            if not os.path.isabs(arch_p):
                arch_p = os.path.join(base, arch_p)
            peer = int(str(bx_cfg.get("peer_sel", 0)), 0)
            bx_map = bxmap.compile_verilog(vfiles, bx_cfg["top"], bx_cfg["pinmap"], arch_p, peer_sel=peer)
        pm = {int(str(k), 0): int(str(v), 0) for k, v in m.get("pinmat", {}).items()}
        raw_rm = m.get("run_mask")
        rm = None
        if raw_rm is not None:
            rm = int(str(raw_rm), 0)
        frames = gpmodel.pack_bitstream(
            e0=eng_maps.get("e0"),
            e1=eng_maps.get("e1"),
            e2=eng_maps.get("e2"),
            bx=bx_map,
            pinmat=pm,
            filt_bypass=int(str(m.get("filt_bypass", 0x3FFF)), 0),
            pipe_cfg=int(str(m.get("pipe_cfg", 0)), 0),
            run_mask=rm,
        )
        with open(args.out, "w") as fh:
            for fr in frames:
                fh.write(fr.hex() + "\n")
        return 0
    return 1


def main(argv=None):
    try:
        return _run(argv)
    except (gpasm.AsmError, bxmap.MapError, OSError, ValueError, KeyError, TypeError, IndexError) as exc:
        sys.stderr.write("gpihost: %s\n" % exc)
        return 1


if __name__ == "__main__":
    sys.exit(main())
