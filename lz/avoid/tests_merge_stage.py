"""`merge.py --reuse-stage` takes a finished stage made from the cells on disk, and nothing else.

Run:  python3 lz/avoid/tests_merge_stage.py

Two tiny made-up cells: no GDAL and no network.
"""
import os
import sqlite3
import sys
import tempfile
import unittest
from unittest import mock

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import common as C  # noqa: E402
import merge as M  # noqa: E402

CELLS = ["n33w107", "n33w108"]


class StageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        for target, name, value in ((C, "CELLS", tmp.name), (M, "STAGE", os.path.join(tmp.name, "stage.sqlite"))):
            p = mock.patch.object(target, name, value)
            p.start()
            self.addCleanup(p.stop)
        for i, cell in enumerate(CELLS):
            self.cell(cell, x=i)

    def cell(self, name, x):
        path = os.path.join(self.dir, f"{name}.sqlite")
        if os.path.exists(path):
            os.remove(path)
        db = sqlite3.connect(path)
        db.execute("CREATE TABLE tiles (x INTEGER, y INTEGER, mask BLOB, slope BLOB)")
        blob = C.pack_tile(np.full((C.TILE, C.TILE), C.WIRES, np.uint8))
        db.executemany("INSERT INTO tiles VALUES (?, 5, ?, ?)", [(x, blob, blob), (9, blob, blob)])
        db.commit()
        db.close()

    def stage(self):
        st, n, merged = M.stage_z12(CELLS)
        st.close()
        self.assertEqual((n, merged), (3, 1))

    def refused(self, because, cells=CELLS):
        with self.assertRaises(SystemExit) as stop:
            M.reuse_stage(cells)
        self.assertIn(because, str(stop.exception))
        self.assertIn("without --reuse-stage", str(stop.exception))

    def edit(self, sql):
        db = sqlite3.connect(M.STAGE)
        db.execute(sql)
        db.commit()
        db.close()

    def test_a_finished_stage_is_taken(self):
        self.stage()
        st, n = M.reuse_stage(CELLS)
        self.assertEqual(n, 3)
        st.close()

    def test_an_interrupted_stage_is_refused(self):
        real = C.unpack_tile
        with mock.patch.object(C, "unpack_tile", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            M.stage_z12(CELLS)                                   # stops where the second cell meets the first
        self.assertIs(C.unpack_tile, real)
        self.assertTrue(os.path.exists(M.STAGE))
        self.refused("never finished")
        self.stage()
        self.edit("DELETE FROM done")
        self.refused("never finished")

    def test_other_cells_or_a_rebuilt_one_are_refused(self):
        self.stage()
        self.refused("cells have changed", cells=CELLS[:1])
        os.utime(os.path.join(self.dir, "n33w108.sqlite"), (1, 1))
        self.refused("cells have changed")

    def test_a_stage_that_lost_tiles_is_refused(self):
        self.stage()
        self.edit("DELETE FROM t WHERE x = 9")
        self.refused("should hold 3")

    def test_main_does_not_start_a_map_from_a_bad_stage(self):
        self.stage()
        self.edit("DROP TABLE done")
        many = CELLS * 401                                       # main wants most of the country
        with mock.patch.object(M, "ok_cells", lambda: many), mock.patch.object(M, "open_mbtiles") as made, \
                mock.patch.object(sys, "argv", ["merge.py", "--reuse-stage", "--out", os.path.join(self.dir, "o", "m.mbtiles")]), \
                self.assertRaises(SystemExit):
            M.main()
        made.assert_not_called()


if __name__ == "__main__":
    unittest.main()
