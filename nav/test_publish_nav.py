#!/usr/bin/env python3
"""Navigation data corrected within its cycle is marked as a correction, and staged data is not dropped.

    python3 nav/test_publish_nav.py

Made-up databases, no network and no huggingface_hub: the host is replaced.
"""
import contextlib
import datetime
import io
import json
import os
import sqlite3
import sys
import tempfile
import types
import unittest
import urllib.error
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import publish_nav as N


def day(offset):
    return (datetime.datetime.now(datetime.timezone.utc).date() + datetime.timedelta(days=offset)).isoformat()


class PublishNavTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        self.hosted, self.sent = None, []
        hub = types.ModuleType("huggingface_hub")
        hub.upload_file = self.upload
        only = {"apt": N.DATASETS["apt"]}
        for p in (mock.patch.dict(sys.modules, {"huggingface_hub": hub}), mock.patch.dict(os.environ, {"HF_TOKEN": "x"}),
                  mock.patch.object(N, "__file__", os.path.join(tmp.name, "publish_nav.py")),   # index.json goes beside it
                  mock.patch.multiple(N, DATASETS=only, hosted_manifest=self.live, verify_anonymous=lambda p: (True, "ok"))):
            p.start()
            self.addCleanup(p.stop)

    def upload(self, path_or_fileobj, path_in_repo, **_):
        self.sent.append(path_in_repo)
        if path_in_repo == "index.json":
            with open(path_or_fileobj) as f:
                self.hosted = json.load(f)

    def live(self):
        if isinstance(self.hosted, Exception):
            raise self.hosted
        if self.hosted is None:
            raise urllib.error.HTTPError("", 404, "none", {}, None)
        return self.hosted

    def build(self, name, cycle="2613", effective=-10):
        path = os.path.join(self.dir, "apt.sqlite")
        if os.path.exists(path):
            os.remove(path)
        db = sqlite3.connect(path)
        db.executescript("create table meta(key, value); create table airport(n); create table runway_end(n);"
                         "create table frequency(n); insert into runway_end values(1); insert into frequency values(1);")
        db.execute("insert into airport values(?)", (name,))
        db.executemany("insert into meta values(?,?)", [("cycle", cycle), ("effective", day(effective)), ("expires", day(effective + 28))])
        db.commit()
        db.close()

    def run_it(self, *flags):
        self.sent = []
        out = io.StringIO()
        with mock.patch.object(sys, "argv", ["publish_nav.py", *flags, "--from-dir", self.dir]), contextlib.redirect_stdout(out):
            N.main()
        return out.getvalue()

    def test_a_correction_is_counted_and_a_repeat_is_not(self):
        self.build("bad")
        self.run_it("--publish")
        first = self.hosted["datasets"]["apt"]
        self.assertNotIn("revision", first, "the first of a cycle looks just as it did before")
        self.run_it("--publish")
        self.assertEqual(self.hosted["datasets"]["apt"], first)

        self.build("good")
        self.run_it("--publish")
        self.assertEqual(self.hosted["datasets"]["apt"]["revision"], 1)
        self.run_it("--publish")
        self.assertEqual(self.hosted["datasets"]["apt"]["revision"], 1)
        self.build("better")
        self.run_it("--publish")
        self.assertEqual(self.hosted["datasets"]["apt"]["revision"], 2)

        self.build("new", cycle="2614", effective=-1)
        self.run_it("--publish")
        self.assertNotIn("revision", self.hosted["datasets"]["apt"])

    def test_correcting_the_live_cycle_keeps_the_staged_one(self):
        self.build("bad")
        self.run_it("--publish")
        self.build("ahead", cycle="2614", effective=18)
        self.run_it("--stage-next")
        staged = self.hosted["next"]
        self.build("good")
        self.run_it("--publish")
        self.assertEqual(self.hosted["next"], staged)

    def test_a_staged_correction_is_counted_and_survives_going_live(self):
        self.build("old")
        self.run_it("--publish")
        self.build("ahead", cycle="2614", effective=18)
        self.run_it("--stage-next")
        self.build("ahead, corrected", cycle="2614", effective=18)
        self.run_it("--stage-next")
        self.assertEqual(self.hosted["next"]["apt"]["revision"], 1)
        rec = dict(self.hosted["next"]["apt"], revision=None)
        self.assertEqual(N.revision(rec, self.hosted), 1)
        self.assertEqual(N.kept_next(self.hosted, {"apt": {"cycle": "2614"}}, day(0)), {}, "now live, so no longer next")

    def test_an_index_that_cannot_be_read_stops_a_publish_and_not_a_rehearsal(self):
        self.build("x")
        self.hosted = TimeoutError("slow")
        for flag in ("--publish", "--stage-next"):
            with self.assertRaises(SystemExit) as stop:
                self.run_it(flag)
            self.assertIn("Nothing was uploaded", str(stop.exception))
        self.assertEqual(self.sent, [])
        self.assertIn("NOTE", self.run_it("--publish", "--dry-run"))


if __name__ == "__main__":
    unittest.main()
