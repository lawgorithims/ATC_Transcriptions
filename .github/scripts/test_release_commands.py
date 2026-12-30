#!/usr/bin/env python3
"""Every command in ios/RELEASING.md names a script that exists and flags that script has.

    python3 .github/scripts/test_release_commands.py

The issue `cycle-watch` opens points there and carries no commands of its own. Reads files only: nothing is run.
"""
import os
import re
import unittest

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
SCRIPT = re.compile(r"(?:python3|bash|\s|^)\s*\"?((?:\./)?(?:ios|charts|nav)/[\w/]+\.(?:py|sh))(.*)")


def read(path):
    with open(os.path.join(ROOT, path)) as f:
        return f.read()


def commands(text):
    """(script, [flags]) for each command in a ```bash block that runs one of ours."""
    out = []
    for block in re.findall(r"```bash\n(.*?)```", text, re.S):
        for line in block.replace("\\\n", " ").splitlines():
            m = SCRIPT.search(line.split("#", 1)[0])
            if m:
                out.append((m.group(1).removeprefix("./"), re.findall(r"(?<!\S)--[\w-]+", m.group(2))))
    return out


def flags(source):
    """The flags a script adds, including the ones build_overview_bases.py adds in a loop."""
    found = set(re.findall(r"add_argument\(\s*\"(--[\w-]+)\"", source))
    loop = re.search(r"for name in \(([^)]*)\):\s*parser\.add_argument\(f\"--\{name\}\"", source)
    return found | {f"--{n}" for n in re.findall(r"\"(\w+)\"", loop.group(1) if loop else "")}


class ReleaseCommands(unittest.TestCase):
    def test_every_script_and_flag_exists(self):
        found = commands(read("ios/RELEASING.md"))
        self.assertGreater(len(found), 12, "the commands were not found: has the layout changed?")
        for script, used in found:
            self.assertTrue(os.path.exists(os.path.join(ROOT, script)), script)
            if script.endswith(".py"):
                self.assertEqual(set(used) - flags(read(script)), set(), script)

    def test_a_cycle_roll_has_every_step(self):
        roll = read("ios/RELEASING.md").split("## 5.")[1].split("## 6.")[0]
        have = {(s.split("/")[-1], f) for s, used in commands(roll) for f in used or [""]}
        for step in [("build_all_packs.sh", ""), ("build_ifr_high_conus.sh", ""), ("publish_packs.py", "--stage-next"),
                     ("publish_packs.py", "--promote"), ("build_cifp.py", "--date"), ("build_apt.py", "--date"),
                     ("build_procedures.py", "--metafile"), ("publish_nav.py", "--stage-next"), ("publish_nav.py", "--publish"),
                     ("publish_nav.py", "--from-dir")]:
            self.assertIn(step, have)
        self.assertNotIn("Resources/nav/", " ".join(re.findall(r"```bash\n(.*?)```", roll, re.S)), "a roll leaves the bundle alone")

    def test_the_issue_sends_people_there_and_nowhere_else(self):
        flow = read(".github/workflows/cycle-watch.yml")
        body = flow[flow.index("const body = ["):flow.index("].join(")]
        self.assertIn("ios/RELEASING.md", body)
        self.assertIn("Cycle rolls are NOT app releases", read("ios/RELEASING.md"))
        self.assertEqual(re.findall(r"\w+\.(?:py|sh)\b", body), [], "commands belong in RELEASING.md")


if __name__ == "__main__":
    unittest.main()
