"""A pack corrected within its cycle: the index says so, and nothing already out changes under a device.

Run:  python3 charts/test_publish_corrected.py

Made-up packs, no network and no huggingface_hub: the host is replaced.
"""
import contextlib
import datetime
import hashlib
import importlib.util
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

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("pp", os.path.join(HERE, "publish_packs.py"))
pp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pp)


def cycle(days):
    d = datetime.datetime.now(datetime.timezone.utc).date() + datetime.timedelta(days=days)
    return d.strftime("%m-%d-%Y")


NOW, NEXT = cycle(-10), cycle(20)
IDS = {"sectional": "A_SEC", "ifr": "ENR_L01", "ifrhigh": "ENR_H01"}


class CorrectedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.out = tmp.name
        self.hosted, self.sent = None, {}
        hub = types.ModuleType("huggingface_hub")
        hub.upload_file = self.upload
        for p in (mock.patch.dict(sys.modules, {"huggingface_hub": hub}), mock.patch.dict(os.environ, {"HF_TOKEN": "x"}),
                  mock.patch.multiple(pp, OUT=self.out, EXPECTED={"sectional": 1, "ifrLow": 1, "ifrHigh": 1},
                                      hosted_manifest=self.live, verify_anonymous=lambda path: (True, "ok"))):
            p.start()
            self.addCleanup(p.stop)

    def upload(self, path_or_fileobj, path_in_repo, **_):
        with open(path_or_fileobj, "rb") as f:
            self.sent[path_in_repo] = f.read()

    def live(self):
        if isinstance(self.hosted, Exception):
            raise self.hosted
        if self.hosted is None:
            raise urllib.error.HTTPError("", 404, "none", {}, None)
        return self.hosted

    def pack(self, name, tile, stamp=NOW):
        path = os.path.join(self.out, f"{name}.mbtiles")
        if os.path.exists(path):
            os.remove(path)
        db = sqlite3.connect(path)
        db.execute("create table metadata(name text, value text)")
        db.executemany("insert into metadata values(?,?)", [("format", "webp"), ("faa_cycle", stamp), ("minzoom", "5"),
                                                            ("maxzoom", "11"), ("bounds", "-106,39,-104,41")])
        db.execute("create table tiles(d blob)")
        db.execute("insert into tiles values(?)", (tile,))
        db.commit()
        db.close()

    def run_it(self, *flags, stamp=NOW):
        """What goes up for `flags`, and the index it leaves live."""
        self.sent = {}
        out = io.StringIO()
        with mock.patch.object(pp, "CYCLE", stamp), mock.patch.object(sys, "argv", ["publish_packs.py", *flags]), \
                contextlib.redirect_stdout(out):
            pp.main()
        if "index.json" in self.sent:
            self.hosted = json.loads(self.sent["index.json"])
        return sorted(set(self.sent) - {"index.json"}), out.getvalue()

    def first(self):
        for name in IDS.values():
            self.pack(name, b"aaaa")
        return self.run_it("--publish")[0]

    def test_every_entry_carries_the_hash_of_its_file(self):
        self.assertEqual(self.first(), [f"c/{NOW}/{d}/{i}.mbtiles" for d, i in sorted(IDS.items())])
        for k in pp.EXPECTED:
            for e in self.hosted[k]:
                self.assertEqual(e["sha256"], hashlib.sha256(self.sent[e["path"]]).hexdigest())

    def test_a_corrected_pack_of_the_same_size_goes_up_beside_the_old_one(self):
        self.first()
        size = self.hosted["sectional"][0]["bytes"]
        self.pack("A_SEC", b"bbbb")
        sent, said = self.run_it("--publish")
        new = self.hosted["sectional"][0]
        self.assertEqual(new["bytes"], size, "precondition: the size says nothing")
        self.assertEqual(sent, [new["path"]], "only the corrected pack, and not over the file in use")
        self.assertEqual(new["path"], f"c/{NOW}/{new['sha256'][:12]}/sectional/A_SEC.mbtiles")
        self.assertIn("CORRECTED A_SEC", said)
        self.assertEqual(self.run_it("--publish")[0], [], "and once")
        self.assertEqual(self.hosted["sectional"][0], new)

    def test_an_index_from_before_the_hashes(self):
        """The one hosted now. The same packs keep their paths, and every one is sent once so that the hash
        is known to be that of the hosted file."""
        self.first()
        paths = {k: self.hosted[k][0]["path"] for k in pp.EXPECTED}
        for k in pp.EXPECTED:
            del self.hosted[k][0]["sha256"]
        with open(os.path.join(self.out, ".published_charts.json"), "w") as f:
            json.dump({p: 1 for p in paths.values()}, f)            # that build recorded sizes
        self.assertEqual(self.run_it("--publish")[0], sorted(paths.values()))
        self.assertEqual({k: self.hosted[k][0]["path"] for k in pp.EXPECTED}, paths)
        self.assertTrue(all("sha256" in self.hosted[k][0] for k in pp.EXPECTED))

    def test_correcting_the_live_cycle_keeps_the_staged_one(self):
        self.first()
        for name in IDS.values():
            self.pack(name, b"next", stamp=NEXT)
        self.run_it("--stage-next", stamp=NEXT)
        staged = self.hosted["next"]
        self.assertEqual(self.hosted["cycle"], NOW)
        for name in IDS.values():
            self.pack(name, b"cccc")
        self.run_it("--publish")
        self.assertEqual(self.hosted["next"], staged)

    def test_a_staged_pack_can_be_corrected_too(self):
        self.first()
        for name in IDS.values():
            self.pack(name, b"next", stamp=NEXT)
        self.run_it("--stage-next", stamp=NEXT)
        self.pack("A_SEC", b"nex2", stamp=NEXT)
        sent, _ = self.run_it("--stage-next", stamp=NEXT)
        self.assertEqual(sent, [self.hosted["next"]["sectional"][0]["path"]])
        self.assertEqual(sent[0].split("/")[2], self.hosted["next"]["sectional"][0]["sha256"][:12])

    def test_an_index_that_cannot_be_read_stops_a_publish_and_not_a_rehearsal(self):
        for name in IDS.values():
            self.pack(name, b"aaaa")
        self.hosted = TimeoutError("slow")
        with self.assertRaises(SystemExit) as stop:
            self.run_it("--publish")
        self.assertIn("Nothing was uploaded", str(stop.exception))
        self.assertEqual(self.sent, {})
        self.assertIn("NOTE", self.run_it("--dry-run")[1])


if __name__ == "__main__":
    unittest.main()
