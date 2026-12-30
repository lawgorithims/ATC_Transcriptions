"""Rebuilding the overview charts must never reuse last cycle's downloads.

The FAA's file names carry no cycle, so an old zip in the work folder looks exactly like a new one, and
its charts would go into the app stamped with the new cycle.

Run:  python3 charts/test_build_overview_bases.py     (no network, nothing is warped)
"""
import io
import os
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True
import build_overview_bases as b

asked = []


def urlopen(request, timeout=0):
    """Stands in for the FAA: every zip holds one file that says which cycle's folder it came from."""
    asked.append(request.full_url)
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as z:
        z.writestr("chart.txt", request.full_url)
    data.seek(0)
    return data


def rebuild(cycle, work):
    """Run the real main() up to the warping; return what each downloaded chart says it is."""
    seen = []

    def build(layer, args, pool):
        for item in b.LAYERS[layer][2]:
            name = os.path.basename(item[0])[:-4]
            with open(os.path.join(args.work, "src", name, "chart.txt")) as f:
                seen.append(f.read())

    b.build = build
    sys.argv = ["build", "--cycle", cycle, "--packs", work, "--clips", work, "--work", work, "--out", work]
    b.main()
    return seen


b.urllib.request.urlopen = urlopen
with tempfile.TemporaryDirectory() as work:
    for cycle in ("12-24-2026", "02-18-2027"):
        seen = rebuild(cycle, work)
        old = [s for s in seen if f"/{cycle}/" not in s]
        if not seen or old:
            sys.exit(f"FAILED: {cycle} was built from {len(old)} of {len(seen)} charts of another cycle: {old[:1]}")
    first = len(asked)
    rebuild("02-18-2027", work)
    if len(asked) != first:
        sys.exit("FAILED: a second run of one cycle downloaded its charts again")
print("ok")
