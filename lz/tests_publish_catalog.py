"""A hosted catalog that cannot be read stops a publish; only a missing one counts as empty.

Run:  python3 lz/tests_publish_catalog.py

No network and no huggingface_hub: both are replaced.
"""
import contextlib
import io
import json
import os
import sys
import tempfile
import types
import unittest
import urllib.error
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import publish as P  # noqa: E402


def http(code):
    return urllib.error.HTTPError(P.BASE_URL, code, "no", {}, None)


class CatalogTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.sent = []
        hub = types.ModuleType("huggingface_hub")
        hub.create_repo = lambda *a, **k: self.sent.append("create_repo")
        hub.HfApi = lambda: types.SimpleNamespace(upload_file=lambda **k: self.sent.append(k["path_in_repo"]))
        entry = {"id": "n33w107", "path": "cells/n33w107.lzpack", "bytes": 1, "sha256": "ab"}
        for p in (mock.patch.dict(sys.modules, {"huggingface_hub": hub}),
                  mock.patch.object(P, "OUT_DIR", tmp.name),
                  mock.patch.object(P, "DONE_PATH", os.path.join(tmp.name, ".published.json")),
                  mock.patch.object(P, "assert_new_packs_are_verified", lambda *a: None),
                  mock.patch.object(P, "catalog_entry", lambda path: dict(entry))):
            p.start()
            self.addCleanup(p.stop)

    def answer(self, what):
        """Every request gets this: an exception, or a body."""
        side = what if isinstance(what, Exception) else (lambda *a, **k: contextlib.closing(io.BytesIO(what)))
        return mock.patch("urllib.request.urlopen", side_effect=side)

    def publish(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            try:
                return P.do_publish({"n33w107": "x"}, "token", False), out.getvalue()
            except SystemExit:
                return None, out.getvalue()

    def test_only_a_404_means_there_is_no_catalog(self):
        with self.answer(http(404)):
            self.assertIsNone(P.fetch_hosted_index())
        for bad in (http(503), http(403), TimeoutError("slow"), urllib.error.URLError("down"), b'{"cells": [', b"[]", b"{}"):
            with self.answer(bad), self.assertRaises(P.HostedIndexError):
                P.fetch_hosted_index()

    def test_a_catalog_that_cannot_be_read_uploads_nothing(self):
        for bad in (http(503), TimeoutError("slow"), b"<html>"):
            with self.answer(bad):
                catalog, said = self.publish()
            self.assertIsNone(catalog)
            self.assertEqual(self.sent, [])
            self.assertIn("nothing was published", said)

    def test_the_other_cells_are_carried_over(self):
        hosted = {"schema": 1, "cells": [{"id": "n34w107", "path": "cells/n34w107.lzpack"}]}
        with self.answer(json.dumps(hosted).encode()):
            catalog, _ = self.publish()
        self.assertEqual([c["id"] for c in catalog["cells"]], ["n33w107", "n34w107"])
        self.assertEqual(self.sent[-1], "index.json")

    def test_the_first_publish_to_an_empty_place_still_works(self):
        with self.answer(http(404)):
            catalog, _ = self.publish()
        self.assertEqual([c["id"] for c in catalog["cells"]], ["n33w107"])

    def test_verify_and_dry_run_say_why(self):
        for args in (["publish.py", "--verify"], ["publish.py", "--dry-run"]):
            out = io.StringIO()
            with self.answer(http(503)), mock.patch.object(sys, "argv", args), \
                    mock.patch.object(P, "local_packs", lambda only=None: {"n33w107": "x"}), \
                    contextlib.redirect_stderr(out), contextlib.redirect_stdout(out), self.assertRaises(SystemExit):
                P.main()
            self.assertIn("HTTP 503", out.getvalue())


if __name__ == "__main__":
    unittest.main()
