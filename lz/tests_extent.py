"""The extent plane stops a run at ground too steep to land on, and an older plane is rebuilt.

Run:  python3 lz/tests_extent.py

Small made-up grids: no terrain, no network, and GDAL is not needed.
"""
import contextlib
import io
import os
import sys
import tempfile
import types
import unittest

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import extent as E  # noqa: E402
import lzcommon as C  # noqa: E402


def package():
    """package.py wants GDAL when it is imported, and nothing tested here uses it."""
    if "osgeo" not in sys.modules:
        osgeo = types.ModuleType("osgeo")
        for name in ("gdal", "osr", "ogr"):
            mod = types.ModuleType(f"osgeo.{name}")
            mod.UseExceptions = lambda: None
            mod.GDT_Byte = 1
            setattr(osgeo, name, mod)
            sys.modules[f"osgeo.{name}"] = mod
        sys.modules["osgeo"] = osgeo
    import package as P
    return P


class ExtentTests(unittest.TestCase):
    # A flat strip 20 cells wide, then a hillside; and on the other side a column with no elevation.
    WEST, FLAT = 10, 20

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.wd = tmp.name
        self.save(hill=30.0)

    def save(self, hill):
        slope = np.zeros((60, self.WEST + self.FLAT + 40), np.float32)      # degrees, as terrain.py writes them
        slope[:, self.WEST - 1] = np.nan
        slope[:, self.WEST + self.FLAT:] = hill
        np.save(os.path.join(self.wd, "slope.npy"), slope)
        np.save(os.path.join(self.wd, "class.npy"), np.full(slope.shape, C.CLASS_OPEN_FIRM, np.uint8))

    def quietly(self, f, *args):
        with contextlib.redirect_stdout(io.StringIO()):
            return f(*args)

    def plane(self):
        return np.load(os.path.join(self.wd, "extent.npy"))

    def test_a_run_stops_at_the_hillside_and_at_unmeasured_ground(self):
        self.quietly(E.build, self.wd)
        run = E._run_lengths(E.open_mask(np.load(os.path.join(self.wd, "class.npy")),
                                         np.load(os.path.join(self.wd, "slope.npy"))), 0, 1)
        self.assertEqual(int(run[30, self.WEST + 5]), self.FLAT)
        ext = self.plane()
        self.assertEqual(int(ext[:, self.WEST + self.FLAT:].max()), 0, "a 30 degree hillside is not open")
        self.assertEqual(int(ext[:, self.WEST - 1].max()), 0, "unmeasured ground is not open")
        self.assertGreater(int(ext[30, self.WEST + 5]), 0)

    def test_the_limit_is_in_degrees(self):
        for hill, open_ in ((14.9, True), (15.0, True), (15.1, False), (74.0, False)):
            self.save(hill)
            self.quietly(E.build, self.wd)
            self.assertEqual(bool(self.plane()[30, -1] > 0), open_, hill)

    def test_verify_finds_a_plane_that_runs_up_the_hillside(self):
        self.quietly(E.build, self.wd)
        self.assertEqual(self.quietly(E.verify, self.wd), 0)
        np.save(os.path.join(self.wd, "extent.npy"), np.full(self.plane().shape, 60, np.uint8))
        self.assertEqual(self.quietly(E.verify, self.wd), 1)

    def test_a_plane_from_an_older_rule_is_rebuilt_although_it_is_newer_than_its_inputs(self):
        P = package()
        path = os.path.join(self.wd, "extent.npy")
        np.save(path, np.full((60, 70), 60, np.uint8))           # what the old rule left: no record beside it
        os.utime(path, (4e9, 4e9))
        self.quietly(P._ensure_extent, self.wd)
        self.assertEqual(int(self.plane()[:, self.WEST + self.FLAT:].max()), 0)

        made = os.stat(path).st_mtime_ns
        self.quietly(P._ensure_extent, self.wd)
        self.assertEqual(os.stat(path).st_mtime_ns, made, "a good plane is not built again")

        os.utime(path, (1, 1))                                   # and one older than its inputs still is
        self.quietly(P._ensure_extent, self.wd)
        self.assertGreater(os.stat(path).st_mtime, 1)


if __name__ == "__main__":
    unittest.main()
