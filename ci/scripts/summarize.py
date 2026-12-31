#!/usr/bin/env python3
"""Turn one xcodebuild log into a few greppable lines.

    summarize.py LABEL LOGFILE EXIT_STATUS SECONDS

Every line it prints for the record starts with `@@LABEL `:

    @@APP error: ios/ATCTranscribe/UI/Some.swift:12:5: error: cannot find 'x' in scope
    @@APP errors-in: 3 ios/ATCTranscribe/UI/Some.swift (changed by this push)
    @@APP warning: …            only for files this push changed (CI_CHANGED_FILES)
    @@APP other: ld: symbol(s) not found for architecture arm64
    @@APP link: "_OBJC_CLASS_$_Something", referenced from:      what the linker could not find
    @@APP failed-command: SwiftCompile normal arm64 ios/…/Some.swift (in target 'ATCTranscribe' …)
    @@RUN tests: class=TrafficAltitudeTests passed=9 failed=0 skipped=0 seconds=0.021
    @@APP result: ** BUILD SUCCEEDED ** exit=0 errors=0 warnings=41 seconds=612

Paths are relative to the repository. `$DD` is the derived-data folder, `$SPM` the packages.
When the command failed, the last lines of the raw log follow, unmarked.
"""
import os
import re
import sys
from collections import Counter, OrderedDict

MAX_ERRORS = 400
MAX_WARNINGS = 200
MAX_OTHER = 80
TAIL_LINES = 60

label, log_path, status, seconds = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
tag = f"@@{label} "

substitutions = []
for variable, name in (("GITHUB_WORKSPACE", ""), ("CI_DD", "$DD"), ("CI_SPM", "$SPM"), ("RUNNER_TEMP", "$TMP")):
    value = os.environ.get(variable, "").rstrip("/")
    if value:
        substitutions.append((value + "/", name + "/" if name else ""))
        substitutions.append(("/private" + value + "/", name + "/" if name else ""))
substitutions.sort(key=lambda s: -len(s[0]))


def relative(text):
    for prefix, name in substitutions:
        text = text.replace(prefix, name)
    return text


changed = set()
changed_path = os.environ.get("CI_CHANGED_FILES", "")
if changed_path and os.path.exists(changed_path):
    with open(changed_path, encoding="utf-8") as f:
        changed = {line.strip() for line in f if line.strip()}

DIAGNOSTIC = re.compile(
    r"^(?P<path>(?:/|<|@)[^:]*):(?P<line>\d+)(?::(?P<col>\d+))?: (?P<kind>error|fatal error|warning): (?P<msg>.*)$")
OTHER = re.compile(
    r"^(?:error: |fatal error: |xcodebuild: error: |ld: |clang: error: |clang\+\+: error: |xcrun: error: "
    r"|Undefined symbols |metal: error: |\s+Command \S+ failed |Testing failed:|\s*Testing cancelled )"
    r"|: error: ")
RESULT = re.compile(r"^\*\* [A-Z ]+ (?:SUCCEEDED|FAILED|INTERRUPTED) \*\*")
TEST_CASE = re.compile(
    r"^Test Case '-\[(?P<cls>[\w.]+) (?P<name>[^\]]+)\]' (?P<res>passed|failed|skipped) \((?P<t>[\d.]+) seconds\)")
EXECUTED = re.compile(r"^\s*Executed \d+ tests?, with ")

try:
    with open(log_path, encoding="utf-8", errors="replace") as f:
        lines = f.read().split("\n")
except OSError as e:
    print(f"{tag}result: no log ({e}) exit={status} seconds={seconds}")
    sys.exit(0)

errors, warnings_changed = OrderedDict(), OrderedDict()
others, results, executed, probe = OrderedDict(), [], [], OrderedDict()
failed_commands = OrderedDict()
tests = OrderedDict()
warning_count = 0
link_context = []

for index, raw in enumerate(lines):
    line = raw.rstrip("\r")
    m = DIAGNOSTIC.match(line)
    if m:
        path = relative(m.group("path"))
        where = f"{path}:{m.group('line')}" + (f":{m.group('col')}" if m.group("col") else "")
        text = f"{where}: {m.group('kind')}: {relative(m.group('msg'))}"
        if m.group("kind") == "warning":
            warning_count += 1
            if path in changed:
                warnings_changed.setdefault(text, None)
        else:
            errors.setdefault(text, (path, int(m.group("line"))))
        continue
    if RESULT.match(line):
        results.append(line.strip())
        continue
    t = TEST_CASE.match(line)
    if t:
        tests[(t.group("cls").split(".")[-1], t.group("name"))] = (t.group("res"), float(t.group("t")))
        continue
    if EXECUTED.match(line):
        executed.append(line.strip())
        continue
    if "CI-METAL " in line:
        probe.setdefault(line[line.index("CI-METAL "):].strip(), None)
        continue
    if OTHER.search(line) and "warning:" not in line:
        others.setdefault(relative(line.strip()), None)
        if line.startswith("Undefined symbols "):
            for following in lines[index + 1:index + 41]:          # the symbols, up to the linker's verdict
                if following.startswith(("ld: ", "clang: ")):
                    break
                link_context.append(relative(following.rstrip()))
        continue
    if line.startswith("The following build commands failed:"):
        for following in lines[index + 1:index + 41]:
            if not following.startswith(("\t", "    ")):
                break
            failed_commands.setdefault(relative(following.strip()), None)

# ---- errors, sorted by file and line -----------------------------------------------------------
ordered = sorted(errors.items(), key=lambda item: (item[1][0], item[1][1]))
for text, _ in ordered[:MAX_ERRORS]:
    print(f"{tag}error: {text}")
if len(ordered) > MAX_ERRORS:
    print(f"{tag}error: … and {len(ordered) - MAX_ERRORS} more, not shown")
per_file = Counter(path for path, _ in errors.values())
for path, count in sorted(per_file.items()):
    mark = " (changed by this push)" if path in changed else ""
    print(f"{tag}errors-in: {count} {path}{mark}")

for text in list(warnings_changed)[:MAX_WARNINGS]:
    print(f"{tag}warning: {text}")
if len(warnings_changed) > MAX_WARNINGS:
    print(f"{tag}warning: … and {len(warnings_changed) - MAX_WARNINGS} more in the changed files, not shown")

for text in list(others)[:MAX_OTHER]:
    print(f"{tag}other: {text}")
for text in link_context[:60]:
    if text.strip():
        print(f"{tag}link: {text}")
for text in list(failed_commands)[:40]:
    print(f"{tag}failed-command: {text}")

# ---- tests -------------------------------------------------------------------------------------
if tests:
    by_class = OrderedDict()
    for (cls, name), (res, t) in tests.items():
        row = by_class.setdefault(cls, {"passed": 0, "failed": 0, "skipped": 0, "seconds": 0.0})
        row[res] += 1
        row["seconds"] += t
        if res != "passed":
            print(f"{tag}{res}: {cls}.{name}")
    for cls, row in by_class.items():
        print(f"{tag}tests: class={cls} passed={row['passed']} failed={row['failed']} "
              f"skipped={row['skipped']} seconds={row['seconds']:.3f}")
    total = Counter(res for res, _ in tests.values())
    print(f"{tag}tests: total={len(tests)} passed={total['passed']} failed={total['failed']} skipped={total['skipped']}")
for text in executed[-3:]:
    print(f"{tag}xctest: {text}")
for text in probe:
    print(f"{tag}log: {text}")

result = " / ".join(OrderedDict.fromkeys(results)) or "no result line"
print(f"{tag}result: {result} exit={status} errors={len(errors)} warnings={warning_count} seconds={seconds}")

if status != 0:
    print(f"::group::last {TAIL_LINES} lines of the {label} log")
    for line in lines[-TAIL_LINES:]:
        print(relative(line.rstrip()))
    print("::endgroup::")
