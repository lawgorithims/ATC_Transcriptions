#!/usr/bin/env python3
"""Rebuild the three overview charts bundled in the app (vfr, ifrlow, ifrhigh; zoom 0-7).

The app draws these wherever no detailed chart pack is loaded, so they must be from the current
cycle. Run this every cycle, after build_all_packs.sh.

    build_overview_bases.py --cycle 12-24-2026 --packs DIR --clips DIR --work DIR --out DIR

--packs holds this cycle's lower-48 packs (each must carry the same faa_cycle stamp). Alaska,
Hawaii, the Caribbean and the Pacific have no packs: they are downloaded from the FAA into --work,
in a folder of their own for each cycle.
"""
import argparse
import concurrent.futures
import datetime
import glob
import os
import re
import sqlite3
import subprocess
import sys
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
FAA = "https://aeronav.faa.gov"
UA = "Mozilla/5.0"
HALF = 20037508.342789244                 # half the Web Mercator world, meters
RES = 2 * HALF / (256 * 2 ** 7)           # one zoom-7 pixel, meters
NORTH, SOUTH = 12600000.0, -2900000.0     # about 75 N to 25 S: Alaska's charts reach past 74 N
CYCLE_DAYS = 56

SECTIONALS = """Anchorage Bethel Cape_Lisburne Cold_Bay Dawson Dutch_Harbor Fairbanks
Hawaiian_Islands Juneau Ketchikan Kodiak McGrath Nome Point_Barrow Seward
Western_Aleutian_Islands""".split()

# (zip path under the FAA cycle folder, file inside, clip shape or None = find the neatline,
#  sides of the 180th meridian to draw: "" = does not cross it)
VFR = [(f"visual/{{c}}/sectional-files/{z}.zip", f"{z.replace('_', ' ')} SEC.tif",
        f"sectional/{z}_SEC", "") for z in SECTIONALS if z != "Western_Aleutian_Islands"]
VFR += [("visual/{c}/sectional-files/Western_Aleutian_Islands.zip",
         f"Western Aleutian Islands {s} SEC.tif",
         f"sectional/Western_Aleutian_Islands_{s}_SEC", "we") for s in ("East", "West")]
VFR += [("visual/{c}/sectional-files/Hawaiian_Islands.zip", f"{s} Islands Inset SEC.tif",
         f"sectional/{s}_Islands_Inset_SEC", "") for s in ("Mariana", "Samoan")]
VFR += [(f"visual/{{c}}/Caribbean/Caribbean_{i}_VFR.zip", f"Caribbean {i} VFR Chart.tif",
         f"caribbean/Caribbean_{i}_VFR_Chart", "") for i in (1, 2)]


def enroute(zipname, tif, clip=True, sides=""):
    return (f"enroute/{{c}}/{zipname}.zip", f"{tif}.tif", f"enroute/{tif}" if clip else None, sides)


# The Pacific route chart is drawn only west of the 180th meridian: farther east its small scale would
# run under the California coast. Hawaii has its own chart.
PACIFIC = [enroute("ENR_P01", "ENR_P01", sides="e"), enroute("ENR_P02", "ENR_P02")]
LOW = PACIFIC + [
       enroute("ENR_AKL01", "ENR_AKL01"), enroute("ENR_AKL02", "ENR_AKL02C"),
       enroute("ENR_AKL02", "ENR_AKL02E"), enroute("ENR_AKL02", "ENR_AKL02W", sides="we"),
       enroute("ENR_AKL03", "ENR_AKL03"), enroute("ENR_AKL04", "ENR_AKL04")]
LOW += [enroute(z, t, clip=False) for z, t in (
    ("DELCB1_tif", "ENR_CL01"), ("DELCB1_tif", "ENR_CL02"), ("DELCB3_tif", "ENR_CL03"),
    ("DELCB5_tif", "ENR_CL05"), ("DELCB5_tif", "ENR_CL06"))]
HIGH = [enroute("ENR_AKH01", "ENR_AKH01"), enroute("ENR_AKH02", "ENR_AKH02", sides="we")]
HIGH += [enroute("DEHCB1_tif", f"ENR_CH0{i}", clip=False) for i in (1, 2, 7, 8)]

LAYERS = {
    "vfr": ("*_SEC.mbtiles", 37, VFR, "FAA VFR sectional (CONUS+AK+HI+Caribbean)"),
    "ifrlow": ("ENR_L*.mbtiles", 37, LOW, "FAA IFR enroute low (CONUS+AK+Pacific+Caribbean)"),
    "ifrhigh": ("ENR_H*.mbtiles", 12, HIGH, "FAA IFR enroute high (CONUS+AK+Caribbean)"),
}


def run(*args):
    """Run a tool; stop the whole build if it fails."""
    done = subprocess.run([str(a) for a in args], capture_output=True, text=True)
    if done.returncode != 0:
        sys.exit(f"FAILED: {' '.join(map(str, args))}\n{done.stderr[-800:]}")
    return done.stdout


def fetch(url, folder):
    """Download and unpack one FAA zip, unless a whole copy is already here."""
    path = os.path.join(folder, os.path.basename(url))
    if not (os.path.exists(path) and zipfile.is_zipfile(path)):
        request = urllib.request.Request(url, headers={"User-Agent": UA})
        with urllib.request.urlopen(request, timeout=120) as reply, open(path + ".part", "wb") as f:
            while chunk := reply.read(1 << 20):
                f.write(chunk)
        os.replace(path + ".part", path)
    target = path[:-4]
    with zipfile.ZipFile(path) as z:
        z.extractall(target)
    return target


def grid(west, south, east, north):
    """Widen a box to whole zoom-7 pixels, so every chart lands on one grid."""
    lo = lambda v: (v + HALF) // RES * RES - HALF
    hi = lambda v: -((HALF - v) // RES * RES - HALF)
    return max(lo(west), -HALF), lo(south), min(hi(east), HALF), hi(north)


def warp(src, dst, box=None, clip=None, alpha=False, extra=()):
    args = ["gdalwarp", "-q", "-overwrite", "-t_srs", "EPSG:3857", "-r", "average",
            "-wo", "SOURCE_EXTRA=16", "-co", "COMPRESS=DEFLATE", "-tr", RES, RES]
    args += ["-te", *box] if box else ["-tap"]
    if clip:
        args += ["-cutline", clip]
        args += [] if box else ["-crop_to_cutline"]
    if alpha:
        args.append("-dstalpha")
    run(*args, *extra, src, dst)
    return dst


def territory(item, cycle, clips, work):
    """One Alaska, Hawaii, Caribbean or Pacific chart, without its collar, on the shared grid."""
    url, tif, clip, sides = item
    src = os.path.join(work, "src", os.path.basename(url)[:-4], tif)
    if not os.path.exists(src):
        sys.exit(f"missing {src}")
    stem = os.path.join(work, "warp", tif[:-4].replace(" ", "_"))
    paletted = "Color Table" in run("gdalinfo", src)
    options = ["-expand", "rgba"] if paletted else []
    shape = os.path.join(clips, clip + ".shp") if clip else None
    if shape is None:
        window = run(sys.executable, os.path.join(HERE, "detect_neatline.py"), src).split()
        options += ["-srcwin", *window]
    elif not os.path.exists(shape):
        sys.exit(f"missing clip {shape}")
    run("gdal_translate", "-q", "-of", "VRT", *options, src, stem + ".vrt")
    if not sides:
        return [warp(stem + ".vrt", stem + ".tif", clip=shape, alpha=not paletted)]
    # A chart across the 180th meridian is warped once per side; in one piece it would smear
    # around the whole world.
    boxes = {"w": grid(-HALF, SOUTH, -HALF * 120 / 180, NORTH),
             "e": grid(HALF * 120 / 180, SOUTH, HALF, NORTH)}
    return [warp(stem + ".vrt", f"{stem}_{side}.tif", boxes[side], shape, not paletted)
            for side in sides]


def pack(path, cycle, work):
    """One lower-48 pack, reduced to zoom 7. Refuses a pack from another cycle."""
    with sqlite3.connect(f"file:{path}?mode=ro", uri=True) as db:
        row = db.execute("select value from metadata where name='faa_cycle'").fetchone()
    if row is None or row[0] != cycle:
        sys.exit(f"{path}: cycle {row}, expected {cycle}")
    name = os.path.basename(path)[:-8]
    return warp(path, os.path.join(work, "warp", name + ".tif"),
                extra=("-ovr", "AUTO-2"))   # from two zooms deeper: the nearest one looks blurred


def build(layer, args, pool):
    pattern, count, items, title = LAYERS[layer]
    packs = sorted(glob.glob(os.path.join(args.packs, pattern)))
    if len(packs) != count:
        sys.exit(f"{layer}: {len(packs)} packs, expected {count}")
    outer = [t for r in pool.map(lambda i: territory(i, args.cycle, args.clips, args.work), items)
             for t in r]
    inner = list(pool.map(lambda p: pack(p, args.cycle, args.work), packs))
    mosaic = os.path.join(args.work, f"{layer}.tif")
    # Later files are drawn on top: the lower 48 wins where it overlaps a neighbor.
    run("gdalwarp", "-q", "-overwrite", "-r", "near", "-tr", RES, RES, "-te",
        *grid(-HALF, SOUTH, HALF, NORTH), "-co", "COMPRESS=DEFLATE", *outer, *inner, mosaic)
    out = os.path.join(args.out, f"{layer}_base.mbtiles")
    if os.path.exists(out):
        os.remove(out)
    run("gdal_translate", "-q", "-of", "MBTILES", "-co", "TILE_FORMAT=WEBP", "-co", "QUALITY=75",
        "-co", "ZOOM_LEVEL_STRATEGY=LOWER", mosaic, out)
    run("gdaladdo", "-q", "-r", "average", out, *(2 ** n for n in range(1, 8)))
    stamp(out, title, args.cycle)


def stamp(path, title, cycle):
    start = datetime.datetime.strptime(cycle, "%m-%d-%Y").date()
    end = start + datetime.timedelta(days=CYCLE_DAYS)
    facts = {"format": "webp", "minzoom": "0", "maxzoom": "7", "type": "baselayer",
             "bounds": "-180,-25,180,72", "version": "2", "cycle": cycle,
             "effective": start.isoformat(), "expires": end.isoformat(),
             "attribution": "FAA / aeronav.faa.gov", "name": title}
    db = sqlite3.connect(path)
    with db:
        db.execute("delete from metadata")
        db.executemany("insert into metadata(name,value) values(?,?)", facts.items())
    db.execute("vacuum")
    levels = db.execute("select zoom_level,count(*) from tiles group by 1 order by 1").fetchall()
    db.close()
    if [z for z, _ in levels] != list(range(8)):
        sys.exit(f"{path}: zoom levels {levels}")
    print(os.path.basename(path), cycle, f"{os.path.getsize(path) / 1e6:.1f} MB", levels)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("cycle", "packs", "clips", "work", "out"):
        parser.add_argument(f"--{name}", required=True)
    args = parser.parse_args()
    if not re.fullmatch(r"\d\d-\d\d-\d{4}", args.cycle):
        sys.exit("--cycle must look like 12-24-2026")
    # The FAA's file names carry no cycle: in one shared folder last cycle's charts would be used again and
    # stamped as this cycle's.
    args.work = os.path.join(args.work, args.cycle)
    for folder in ("src", "warp"):
        os.makedirs(os.path.join(args.work, folder), exist_ok=True)
    os.makedirs(args.out, exist_ok=True)
    urls = sorted({f"{FAA}/{i[0].format(c=args.cycle)}" for l in LAYERS.values() for i in l[2]})
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        list(pool.map(lambda u: fetch(u, os.path.join(args.work, "src")), urls))
        for layer in LAYERS:
            build(layer, args, pool)


if __name__ == "__main__":
    main()
