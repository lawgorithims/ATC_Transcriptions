#!/usr/bin/env python3
"""measure_panels.py — measure each FAA chart's map panel from the FAA image itself.

Writes the table the app's on-device chart compiler (Core/ChartBuild) uses to trim collars. It reads ONLY
FAA rasters (public domain). It does not read jlmcgraw/aviationCharts (GPL-3.0), whose clip shapes must
not end up inside the app.

  sectional : the collar ends on a meridian (west) and a parallel (south); the map runs off the sheet on
              the other sides unless a border is found there too. Stored as W/S/E/N degrees.
  enroute   : a ruled rectangle in sheet space. Stored as 4 corners in the sheet's Lambert metres, which
              survive the FAA re-cutting the sheet a few pixels either way between editions.

    measure_panels.py WORKDIR OUT.json [JOBS]     (WORKDIR holds the FAA zips a chart build downloaded)
"""
import sys, os, json, math, zipfile, io
from concurrent.futures import ProcessPoolExecutor
import numpy as np
from osgeo import gdal, osr
gdal.UseExceptions()

def mem(name, data):
    p = f"/vsimem/{os.getpid()}_{name}"; gdal.FileFromMemBuffer(p, data); return p

def load(work, kind, n):
    if kind == "sec":
        z = zipfile.ZipFile(f"{work}/{n}.zip"); m = [i for i in z.namelist() if i.lower().endswith(".tif")][0]
    elif kind == "high":
        z = zipfile.ZipFile(f"{work}/{n}.zip"); m = n + ".tif"
    else:
        d = zipfile.ZipFile(f"{work}/DDECUS.zip"); zn = n + ".zip"
        if zn not in d.namelist(): zn = n.rstrip("NS") + ".zip"
        z = zipfile.ZipFile(io.BytesIO(d.read(zn))); m = n + ".tif"
    return gdal.Open(mem(n, z.read(m)))

def sectional(ds):
    st = 6; W, H = ds.RasterXSize // st, ds.RasterYSize // st
    idx = ds.GetRasterBand(1).ReadAsArray(buf_xsize=W, buf_ysize=H)
    ct = ds.GetRasterBand(1).GetColorTable()
    lut = np.array([min(ct.GetColorEntry(i)[:3]) >= 250 for i in range(ct.GetCount())] + [False] * (256 - ct.GetCount()))
    white = lut[idx].astype(np.float32)
    g = ds.GetGeoTransform(); xs = g[0] + (np.arange(W) + .5) * st * g[1]; ys = g[3] + (np.arange(H) + .5) * st * g[5]
    sr = osr.SpatialReference(ds.GetProjection()); ll = osr.SpatialReference(); ll.ImportFromEPSG(4269)
    ll.SetAxisMappingStrategy(osr.OAMS_TRADITIONAL_GIS_ORDER); sr.SetAxisMappingStrategy(osr.OAMS_TRADITIONAL_GIS_ORDER)
    t = osr.CoordinateTransformation(sr, ll); X, Y = np.meshgrid(xs[::4], ys[::4])
    p = np.array(t.TransformPoints(np.c_[X.ravel(), Y.ravel()])); lon = p[:, 0].reshape(X.shape); lat = p[:, 1].reshape(X.shape)
    wh = white[::4, ::4]
    E0, N0 = np.meshgrid(xs[::4], ys[::4])
    def scan(coord, sel, lo_side, step, near, far, span):
        """Strongest white-outside / tinted-inside step of `coord` over the pixels in `sel`."""
        c0, c1 = coord[sel].min(), coord[sel].max(); s = -1 if lo_side else 1; best = (0., None)
        a, b = (c0, c0 + span) if lo_side else (c1 - span, c1)
        for k in np.arange(math.ceil(a / step), math.floor(b / step) + 1):
            c = k * step; o = sel & (s * (coord - c) > near) & (s * (coord - c) < far); i = sel & (s * (c - coord) > near) & (s * (c - coord) < far)
            if o.sum() < 150 or i.sum() < 150: continue
            d = wh[o].mean() - wh[i].mean()
            if d > best[0]: best = (float(d), float(c))
        return best
    out = {"dbg": {}}
    mid = lambda c, p, q: (c > np.percentile(c, p)) & (c < np.percentile(c, q))
    dw, w = scan(lon, mid(lat, 15, 85), True, 1 / 60, .008, .045, 2.2)
    out["w"] = round(w, 4)
    m = (lon > w + .1) & mid(lon, 12, 88)
    for k, lo, geo, prj, sel in (("s", True, lat, N0, m), ("n", False, lat, N0, m), ("e", False, lon, E0, mid(lat, 15, 85))):
        dg, cg = scan(geo, sel, lo, 1 / 60, .008, .045, 1.0); dp, cp = scan(prj, sel, lo, 500, 700, 4500, 90000)
        out["dbg"][k] = [round(dg, 2), round(dp, 2)]
        if max(dg, dp) < .45: continue                       # the map runs off the sheet on this side
        if dp > dg + .03: out[k + "m"] = round(cp)
        else: out[k] = round(cg, 4)
    out["dbg"]["w"] = round(dw, 2)
    m0 = sr; out["proj"] = [round(m0.GetProjParm(q), 6) for q in ("latitude_of_origin", "central_meridian", "standard_parallel_1", "standard_parallel_2")]
    out["sheet"] = [round(xs[0]), round(ys[-1]), round(xs[-1]), round(ys[0])]
    return out

def enroute(ds):
    W, H = ds.RasterXSize, ds.RasterYSize; st = 4
    a = ds.ReadAsArray(buf_xsize=W // st, buf_ysize=H // st, resample_alg=gdal.GRIORA_Average).mean(axis=0)
    dark = a < 170
    # rows are measured over the middle of the sheet and columns over its full height; keep long rules
    def runs(v):
        o = []
        for i in np.where(v > .80)[0]:
            if o and i - o[-1][1] <= 1: o[-1][1] = i
            else: o.append([i, i])
        return [(int(p) * st, (int(q) + 1) * st) for p, q in o]
    def panel(r):
        """The widest gap between rules is the map. A rule just past it is still the border: a long airway or
        boundary printed close to the edge looks the same as a rule."""
        k = max(range(len(r) - 1), key=lambda i: r[i + 1][0] - r[i][1]); lo, hi = r[k][1], r[k + 1][0]
        if k + 2 < len(r) and r[k + 2][0] - r[k + 1][1] < 160 and r[k + 1][1] - r[k + 1][0] < 6: hi = r[k + 2][0]
        return lo, hi
    c = runs(dark.mean(axis=0))
    if len(c) < 2: return {"err": f"cols {c}"}
    x0, x1 = panel(c); r = runs(dark[:, x0 // st + 2:x1 // st - 2].mean(axis=1))
    if len(r) < 2: return {"err": f"rows {r}"}
    k = max(range(len(r) - 1), key=lambda i: r[i + 1][0] - r[i][1]); y0, y1 = r[k][1], r[k + 1][0]
    g = ds.GetGeoTransform()
    return {"px": [x0, y0, x1, y1], "size": [W, H],
            "quad": [[round(g[0] + x * g[1] + y * g[2]), round(g[3] + x * g[4] + y * g[5])] for x, y in ((x0, y0), (x1, y0), (x1, y1), (x0, y1))]}

# Legends, insets and tabs printed over or outside the main map, read off the FAA sheets by eye (sheet pixels).
# Written to the table as polygons in the sheet's Lambert metres, like everything else.
rect = lambda x0, y0, x1, y1: [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]
EXCEPTIONS = {
    "Jacksonville": {"cut": [rect(13600, -50, 17400, 3480)]},                          # Orlando/Tampa inset
    "Los_Angeles": {"w": -122.0, "cut": [rect(-50, -50, 1585, 6265), rect(-50, 3270, 1745, 4230),
                                         rect(-50, 8055, 4675, 12500)]},               # legend, tint bar, LA inset
    "Charlotte": {"cut": [rect(16690, -50, 17400, 12500)]},                            # white strip right of the map
    "Halifax": {"add": [rect(6245, 11100, 7950, 12235)]},                              # tab south of 44N
    "Miami": {"add": [rect(1795, 60, 4005, 1100)]},                                    # Tampa tab above the notes
    "ENR_L34": {"cut": [[[21625, 0], [21625, 249], [21758, 3111], [22345, 4249], [23900, 4625], [24100, 0]]]},
    "ENR_H04": {"cut": [rect(-50, 3050, 2365, 8100)]},                                 # special-use airspace table
}

def one(a):
    work, kind, n = a
    try:
        ds = load(work, kind, n); r = (sectional if kind == "sec" else enroute)(ds); g = ds.GetGeoTransform()
        for k, v in EXCEPTIONS.get(n, {}).items():
            r[k] = v if k == "w" else [[[round(g[0] + x * g[1] + y * g[2]), round(g[3] + x * g[4] + y * g[5])] for x, y in p] for p in v]
        r.pop("dbg", None); return n, r
    except Exception as e: return n, {"err": repr(e)}

if __name__ == "__main__":
    work, out = sys.argv[1:3]; conf = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "charts.conf")).read()
    arr = lambda k: conf.split(k + "=(")[1].split(")")[0].split()
    jobs = [(work, "sec", n) for n in arr("SECTIONALS_CONUS")] + [(work, "low", n) for n in arr("IFR_LOW_CONUS")] + [(work, "high", n) for n in arr("IFR_HIGH_CONUS")]
    with ProcessPoolExecutor(int(sys.argv[3]) if len(sys.argv) > 3 else 3) as p: r = dict(p.map(one, jobs))
    json.dump(r, open(out, "w"), indent=1)
    for n, v in r.items(): print(n, json.dumps(v) if "quad" not in v else f"{v['px']} of {v['size']}")
