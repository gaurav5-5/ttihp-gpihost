#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""check_sram_gap.py <macro.gds> [config.json]: no metal of the SRAM lies in the way of the supply stripes.

The supply stripes of the core grid run over the SRAM macro on Metal4, along its supply columns. The VDD! column ends and
the VDDARRAY! column starts 6.64 um further on. The LEF blocks Metal4 in between; src/pdn_cfg.tcl lets the stripe pass there.
This check reads the macro's GDS: outside the pin columns, no Metal4 or via may lie under a stripe or closer to it than the
Metal4 spacing. Stripe numbers and macro place come from src/config.json. Needs the Python module klayout.
Exit status 0: pass, 1: fail.
"""
import json
import pathlib
import sys

import klayout.db as db

CORE_LEFT = 2.88      # left edge of the core area, um
SPACING = 0.21        # Metal4 spacing in the macro's LEF, um
LAYERS = {"Metal4": (50, 0), "Via3": (49, 0), "TopVia1": (125, 0)}
METAL4_PIN = (50, 2)


def main():
    root = pathlib.Path(__file__).resolve().parents[3]
    config_path = sys.argv[2] if len(sys.argv) > 2 else root / "src" / "config.json"
    config = json.loads(pathlib.Path(config_path).read_text())
    macro = next(iter(config["MACROS"].values()))
    place = next(iter(macro["instances"].values()))
    left = float(place["location"][0])
    if place["orientation"] not in ("N", "FS"):
        print("FAIL: orientation", place["orientation"], "is not handled")
        return 1

    layout = db.Layout()
    layout.read(sys.argv[1])
    top = layout.top_cell()
    unit = layout.dbu

    def region(layer):
        return db.Region(top.begin_shapes_rec(layout.layer(*layer))).merged()

    real = {name: region(layer) for name, layer in LAYERS.items()}
    pins = region(METAL4_PIN)
    width, height = top.dbbox().right, top.dbbox().top

    stripe_width = float(config["FP_PDN_VWIDTH"])
    pair = stripe_width + float(config["FP_PDN_VSPACING"])
    failed = gaps = stripes = 0
    start = CORE_LEFT + float(config["FP_PDN_VOFFSET"]) - stripe_width / 2 - left
    while start < width:
        for x in (start, start + pair):
            if x < 0 or x + stripe_width > width:
                continue
            stripes += 1
            stripe = db.Region(db.DBox(x, 0, x + stripe_width, height).to_itype(unit))
            for piece in (stripe - pins).each():
                gaps += 1
                gap = db.Region(piece)
                near = gap.sized(round(SPACING / unit), 0, 2)
                box = piece.bbox().to_dtype(unit)
                found = [name for name, shapes in real.items() if (shapes & near).count()]
                if found:
                    failed += 1
                    print("FAIL: %s in the way of the stripe at macro %s" % (", ".join(found), box))
                else:
                    print("ok: nothing in the way at macro %s" % box)
        start += float(config["FP_PDN_VPITCH"])
    if not gaps:
        failed += 1
        print("FAIL: no gap found, so nothing was checked")
    print("%s: %d stripes, %d gaps, %d failed" % ("FAIL" if failed else "PASS", stripes, gaps, failed))
    return int(failed > 0)


sys.exit(main())
