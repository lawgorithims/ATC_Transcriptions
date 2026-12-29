#!/usr/bin/env python3
"""Turn measure_panels.py output into the table the app ships (ios/.../Resources/nav/chart_panels.json).

usage: make_panel_table.py PANELS.json INDEX.json DOWNLOADS.json OUT.json

INDEX.json is the published chart index: it supplies each chart's bounds and base zoom, so a chart compiled on
a phone is catalogued exactly like the hosted one. DOWNLOADS.json maps pack id -> FAA zip size in bytes.
"""
import json, sys

KEEP = ("w", "s", "e", "n", "sm", "em", "nm", "quad", "cut", "add")
panels, index, sizes = (json.load(open(p)) for p in sys.argv[1:4])
packs = {e["id"]: e for k in ("sectional", "ifrLow", "ifrHigh") for e in index[k]}
out = {}
for name, v in panels.items():
    if "err" in v: sys.exit(f"{name}: {v['err']}")
    i = name if name.startswith("ENR_") else name + "_SEC"
    out[i] = {k: v[k] for k in KEEP if k in v}
    out[i].update(bounds=[round(b, 4) for b in packs[i]["bounds"]], z=packs[i]["maxzoom"], bytes=sizes[i])
if set(out) != set(packs): sys.exit(f"table and index disagree: {sorted(set(out) ^ set(packs))}")
json.dump(out, open(sys.argv[4], "w"), separators=(",", ":"), sort_keys=True)
print(len(out), "charts")
