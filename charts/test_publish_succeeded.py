"""Publishing a cycle that the staged one has already replaced.

Run:  python3 charts/test_publish_succeeded.py

Uses the made-up packs and the replaced host of test_publish_corrected.py.
"""
import copy
import datetime
import types
import unittest
from unittest import mock

import test_publish_corrected as base
from test_publish_corrected import IDS, NEXT, NOW, pp


class SucceededTests(base.CorrectedTests):
    """The clock is set to the day the staged cycle starts, before and after 09:01Z."""

    def staged(self):
        self.first()
        for name in IDS.values():
            self.pack(name, b"next", stamp=NEXT)
        self.run_it("--stage-next", stamp=NEXT)
        for name in IDS.values():
            self.pack(name, b"cccc")

    def at(self, hour):
        day = datetime.datetime.strptime(NEXT, "%m-%d-%Y")

        class Clock(datetime.datetime):
            @classmethod
            def now(cls, tz=None):
                return cls(day.year, day.month, day.day, hour, tzinfo=tz)

        shim = types.SimpleNamespace(datetime=Clock, date=datetime.date, time=datetime.time,
                                     timezone=datetime.timezone, timedelta=datetime.timedelta)
        return mock.patch.object(pp, "datetime", shim)

    def test_the_old_cycle_is_refused_once_the_staged_one_has_started(self):
        self.staged()
        before = copy.deepcopy(self.hosted)
        for flag in ("--publish", "--dry-run"):
            with self.at(10), self.assertRaises(SystemExit) as stop:
                self.run_it(flag)
            self.assertIn("--promote", str(stop.exception))
            self.assertEqual(self.sent, {}, "nothing goes up")
        self.assertEqual(self.hosted, before)
        with self.at(10):
            self.run_it("--promote", stamp=NEXT)
        self.assertEqual(self.hosted["cycle"], NEXT, "and what it says to do works")

    def test_the_old_cycle_can_be_corrected_until_then(self):
        self.staged()
        with self.at(8):
            self.run_it("--publish")
        self.assertEqual(self.hosted["next"]["cycle"], NEXT)

    def test_the_new_cycle_can_be_published_without_promoting(self):
        self.staged()
        for name in IDS.values():
            self.pack(name, b"next", stamp=NEXT)
        with self.at(10):
            self.run_it("--publish", stamp=NEXT)
        self.assertEqual(self.hosted["cycle"], NEXT)
        self.assertNotIn("next", self.hosted)


# The tests of the class this builds on run from their own file.
for _name in [n for n in dir(base.CorrectedTests) if n.startswith("test_")]:
    setattr(SucceededTests, _name, None)
del base


if __name__ == "__main__":
    unittest.main()
