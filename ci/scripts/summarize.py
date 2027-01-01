#!/usr/bin/env python3
"""Turn one xcodebuild log into a few greppable lines.

    summarize.py LABEL LOGFILE EXIT_STATUS SECONDS

Every line it prints for the record starts with `@@LABEL `:

    @@APP error: ios/ATCTranscribe/UI/Some.swift:12:5: error: cannot find 'x' in scope
    @@APP errors-in: 3 ios/ATCTranscribe/UI/Some.swift (changed)
    @@APP warning: …            only for the changed files (CI_CHANGED_FILES, see toolchain.sh)
    @@APP other: ld: symbol(s) not found for architecture arm64
    @@APP link: "_OBJC_CLASS_$_Something", referenced from:      what the linker could not find
    @@APP failed-command: SwiftCompile normal arm64 ios/…/Some.swift (in target 'ATCTranscribe' …)
    @@RUN tests: class=TrafficAltitudeTests passed=9 failed=0 skipped=0 seconds=0.021
    @@APP result: ** BUILD SUCCEEDED ** exit=0 errors=0 warnings=41 seconds=612

With CI_PER_TEST=1 in the environment (the UI tests: few, slow, and each one of interest) there is
a line for every test method in place of the lines per class, and under a test that failed or was
skipped, what XCTest said about it:

    @@UIRUN test: passed MapControlsUITests/testZoomAndCenterControls seconds=31.412
    @@UIRUN test: failed MapControlsUITests/testLayersMenuTwoColumnPanel seconds=48.120
    @@UIRUN failure: testLayersMenuTwoColumnPanel: ios/…/MapControlsUITests.swift:105: XCTAssertTrue failed - …
    @@UIRUN test: skipped ConsoleUITests/test5_proofOfLifeButton seconds=0.004
    @@UIRUN skip: test5_proofOfLifeButton: ios/…/UITestFeatures.swift:29: Test skipped - …
    @@UIRUN test: failed SomeUITests/testThatHung seconds=69.850      stopped at its time allowance
    @@UIRUN failure: testThatHung: stopped by XCTest: it exceeded its execution time allowance of 1 minute
    @@UIRUN test: unfinished SomeUITests/testCutOff                   it started and no result followed
    @@UIRUN tests: total=5 passed=1 failed=2 skipped=1 unfinished=1 seconds=149.386
    @@UIRUN location question: the listed tests looked for it 2 times and had to answer it 0 times

The tests of the class CI_FIRST_LAUNCH_CLASS names, if any, are not among these: that is the job's
own start of the app before the listed tests (see run_ui_tests.sh), and it gets one line:

    @@UIRUN first launch: the app was started once before the listed tests; the system's location question came up and was answered seconds=21.702

Paths are relative to the repository. `$DD` is the derived-data folder, `$SPM` the packages.
When the command failed, the last lines of the raw log follow, unmarked; with CI_PER_TEST=1, so do
the last lines of each test that did not pass.
"""
import os
import re
import sys
from collections import Counter, OrderedDict, deque

MAX_ERRORS = 400
MAX_WARNINGS = 200
MAX_OTHER = 80
TAIL_LINES = 60
PER_TEST = os.environ.get("CI_PER_TEST", "") == "1"
FIRST_LAUNCH = os.environ.get("CI_FIRST_LAUNCH_CLASS", "") or None    # see run_ui_tests.sh
LOCATION_LOOK = 'for "Allow While Using App" Button to exist'
LOCATION_TAP = 'Tap "Allow While Using App" Button'
MAX_NOTES_PER_TEST = 4          # failure messages printed for one test
MAX_NOTE_CHARS = 360            # … and how much of each
TEST_TAIL_LINES = 30            # of a test that did not pass, in the unmarked part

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
# For CI_PER_TEST. What XCTest writes when a test fails or is skipped names the test:
#   /path/File.swift:28: error: -[Module.Class testName] : XCTAssertTrue failed - the message
#   /path/File.swift:29: -[Module.Class testName] : Test skipped - the reason
TEST_STARTED = re.compile(r"^Test Case '-\[(?P<cls>[\w.]+) (?P<name>[^\]]+)\]' started\.")
XCT_MESSAGE = re.compile(r"^-\[(?P<cls>[\w.]+) (?P<name>[^\]]+)\] : (?P<text>.*)$")
XCT_SKIP = re.compile(
    r"^(?P<path>(?:/|<)[^:]*):(?P<line>\d+): -\[(?P<cls>[\w.]+) (?P<name>[^\]]+)\] : (?P<text>Test skipped.*)$")
# A test that XCTest stopped at its time allowance gets this line and no result line: the test
# runner is killed with it and started again for the tests that remain.
TEST_STOPPED = re.compile(
    r"^Test Case '-\[(?P<cls>[\w.]+) (?P<name>[^\]]+)\]' exceeded execution time allowance of (?P<allowance>[^.]+)\.")
STEP_TIME = re.compile(r"^\s+t =\s+(?P<t>\d+(?:\.\d+)?)s ")          # a step of a UI test, timed from its start
# A line that cannot be the rest of a message that went on past its first line.
NOT_A_CONTINUATION = re.compile(r"^(?:\s+t = |Test Case |Test Suite |\s*Executed |\*\* |/|<|\s*$)")
# Said outside any one test, and worth a line: the test runner died, or would not start.
RUNNER_TROUBLE = re.compile(
    r"Restarting after unexpected exit|[Ff]ailed to (?:install|launch) "
    r"|[Ll]ost connection to the test|[Tt]est runner (?:exited|crashed|hung|never began)|Test crashed with signal")


def test_key(match):
    return match.group("cls").split(".")[-1], match.group("name")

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
started, notes, tails, current = OrderedDict(), {}, {}, None      # for CI_PER_TEST
stopped, last_step = OrderedDict(), {}
looked, answered = Counter(), Counter()


def note(owner, index, where, text):
    """Keep what XCTest said about a test, with the start of the lines it went on for."""
    more = []
    for following in lines[index + 1:index + 3]:
        if NOT_A_CONTINUATION.match(following):
            break
        more.append(following.strip())
    whole = relative(" ".join([f"{where}: {text}"] + more))
    notes.setdefault(owner, OrderedDict()).setdefault(whole, None)


for index, raw in enumerate(lines):
    line = raw.rstrip("\r")
    if PER_TEST:
        s = TEST_STARTED.match(line)
        if s:
            current = test_key(s)
            started.setdefault(current, None)
            tails[current] = deque(maxlen=TEST_TAIL_LINES)
            continue
        if current is not None:
            tails[current].append(line)
            step = STEP_TIME.match(line)
            if step:
                last_step[current] = float(step.group("t"))
                if LOCATION_LOOK in line:
                    looked[current] += 1
                elif LOCATION_TAP in line:
                    answered[current] += 1
        o = TEST_STOPPED.match(line)
        if o:
            stopped[test_key(o)] = o.group("allowance")
            continue
        k = XCT_SKIP.match(line)
        if k:
            note(test_key(k), index, f"{relative(k.group('path'))}:{k.group('line')}", k.group("text"))
            continue
        if RUNNER_TROUBLE.search(line) and not DIAGNOSTIC.match(line):
            others.setdefault(relative(line.strip()), None)
            continue
    m = DIAGNOSTIC.match(line)
    if m:
        path = relative(m.group("path"))
        where = f"{path}:{m.group('line')}" + (f":{m.group('col')}" if m.group("col") else "")
        text = f"{where}: {m.group('kind')}: {relative(m.group('msg'))}"
        x = XCT_MESSAGE.match(m.group("msg")) if PER_TEST and m.group("kind") != "warning" else None
        if x:
            note(test_key(x), index, where, x.group("text"))
            continue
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
        current = None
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
    mark = " (changed)" if path in changed else ""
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
def cut(text):
    return text if len(text) <= MAX_NOTE_CHARS else text[:MAX_NOTE_CHARS - 1].rstrip() + "…"


# A test XCTest stopped has no result line: it failed, after as long as its last step says.
for key, allowance in stopped.items():
    notes.setdefault(key, OrderedDict()).setdefault(
        f"stopped by XCTest: it exceeded its execution time allowance of {allowance} "
        "(UI_TEST_ALLOWANCE_S in the workflow)", None)
    tests.setdefault(key, ("failed", last_step.get(key, 0.0)))
# The job's own first start of the app is not one of the listed tests: it has a line of its own.
for key in [k for k in list(started) + list(tests) if PER_TEST and k[0] == FIRST_LAUNCH]:
    if key not in started:
        continue
    res, t = tests.pop(key, ("unfinished", last_step.get(key, 0.0)))
    del started[key]
    question = "came up and was answered" if answered[key] else "did not come up"
    if res == "passed":
        print(f"{tag}first launch: the app was started once before the listed tests; "
              f"the system's location question {question} seconds={t:.3f}")
    else:
        print(f"{tag}first launch: {res} {key[0]}/{key[1]} seconds={t:.3f} "
              f"(the job's own start of the app before the listed tests; the location question {question})")
        for text in list(notes.get(key, ()))[:MAX_NOTES_PER_TEST]:
            print(f"{tag}failure: {key[1]}: {cut(text)}")
unfinished = [key for key in started if key not in tests]
if PER_TEST and (tests or unfinished):
    for cls, name in list(started) + [key for key in tests if key not in started]:
        if (cls, name) not in tests:
            print(f"{tag}test: unfinished {cls}/{name} it started and no result followed, "
                  f"{last_step.get((cls, name), 0.0):.0f} s into it (the run was stopped, or the test runner died)")
            for text in list(notes.get((cls, name), ()))[:MAX_NOTES_PER_TEST]:
                print(f"{tag}failure: {name}: {cut(text)}")
            continue
        res, t = tests[(cls, name)]
        print(f"{tag}test: {res} {cls}/{name} seconds={t:.3f}")
        said = list(notes.get((cls, name), ()))
        kind = "skip" if res == "skipped" else "failure"
        for text in said[:MAX_NOTES_PER_TEST]:
            print(f"{tag}{kind}: {name}: {cut(text)}")
        if len(said) > MAX_NOTES_PER_TEST:
            print(f"{tag}{kind}: {name}: … and {len(said) - MAX_NOTES_PER_TEST} more, not shown")
        if res == "failed" and not said:
            print(f"{tag}failure: {name}: XCTest gave no message with a file and a line; see the end of the log")
    total = Counter(res for res, _ in tests.values())
    print(f"{tag}tests: total={len(tests) + len(unfinished)} passed={total['passed']} failed={total['failed']} "
          f"skipped={total['skipped']} unfinished={len(unfinished)} "
          f"seconds={sum(t for _, t in tests.values()):.3f}")
    # Many of the UI tests look for the button of the system's location question when the app has
    # started, and tap it if it is there. XCTest writes down every step, so it can be counted.
    met = [f"{cls}/{name}" for (cls, name), n in answered.items() if n and cls != FIRST_LAUNCH]
    print(f"{tag}location question: the listed tests looked for it "
          f"{sum(n for (cls, _), n in looked.items() if cls != FIRST_LAUNCH)} times and had to answer it "
          f"{len(met)} times" + (f": {', '.join(met)}" if met else ""))
elif tests:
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
for text in () if PER_TEST else executed[-3:]:       # per test, the lines above say it better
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

# What each test that did not pass was doing at its end. Unmarked: it is for reading in the log.
if PER_TEST:
    for key in [k for k, (res, _) in tests.items() if res == "failed"] + unfinished:
        print(f"::group::{key[0]}/{key[1]}: the last {len(tails.get(key, ()))} lines it wrote")
        for line in tails.get(key, ()):
            print(relative(line.rstrip())[:400])
        print("::endgroup::")
