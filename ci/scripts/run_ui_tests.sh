#!/bin/bash
# Run the UI tests named in ci/ui-only-testing.txt in the simulator, one after another, and say in
# the job log what each of them did. The bundle was built by the step before, through the scheme
# CIUITests that prepare.sh adds.
#
#   @@UIRUN asked for: …
#   @@UIRUN first launch: …                   the job's own start of the app before the listed tests
#   @@UIRUN test: passed|failed|skipped|unfinished Class/testMethod seconds=…    one per test method
#   @@UIRUN failure: testMethod: file:line: what XCTest said                      under a failed test
#   @@UIRUN skip: testMethod: file:line: Test skipped - why                       under a skipped one
#   @@UIRUN tests: total=… passed=… failed=… skipped=… unfinished=… seconds=…
#   @@UIRUN location question: …              whether a listed test met the system's location question
#   @@UIRUN result: ** TEST EXECUTE SUCCEEDED ** exit=0 …
#   @@UIRUN missing: a name in the list that ran no test
#
# For the first test that fails, the simulator's screen as it was when the test said so follows
# as the screenshot `ui-after-failure` (no artifact is uploaded; see shot.sh), and a crash of the
# app, if it left a report, as `@@CRASH` lines.
#
# The exit status says whether every listed test ran and passed. The workflow does not let it
# change the colour of the job; it is the `ui-tests-run` of the `@@VERDICT` line.
set -uo pipefail

bundle_id=com.flycommsight.atctranscribe
app="$CI_DD/Build/Products/Debug-iphonesimulator/ATCTranscribe.app"
log="$RUNNER_TEMP/xcodebuild-UIRUN.log"
out="$RUNNER_TEMP/ui"
reports=~/Library/Logs/DiagnosticReports
allowance="${UI_TEST_ALLOWANCE_S:-300}"
max_shots="${UI_FAILURE_SHOTS:-1}"
first_launch=AAFirstLaunchUITests          # ci/shims/uitests; prepare.sh put it with the UI tests

# A name that is not of the UI-test target is not handed to xcodebuild, which would refuse the
# whole run for it ("not a member of the scheme"); it is reported as missing at the end.
only=()
asked=()
while IFS= read -r name; do
  asked+=("$name")
  case "$name" in ATCTranscribeUITests/?*) only+=("-only-testing:$name") ;; esac
done < <(bash ci/scripts/list.sh ci/ui-only-testing.txt)
if [ ${#asked[@]} -eq 0 ]; then
  echo "@@UIRUN nothing is named in ci/ui-only-testing.txt"
  exit 0
fi
echo "@@UIRUN asked for: ${asked[*]}"

[ -d "$app" ] || { echo "@@UIRUN no built app at ${app#"$RUNNER_TEMP"/}"; exit 1; }
rm -rf "$out" "$log"
mkdir -p "$out"
echo "== simulator: $SIM_NAME ($SIM_OS)"
xcrun simctl bootstatus "$SIM_UDID" -b > "$out/boot.log" 2>&1 \
  || { tail -5 "$out/boot.log"; echo "@@UIRUN the simulator did not boot"; exit 1; }

# THE SYSTEM'S LOCATION QUESTION IS ANSWERED BEFORE THE LISTED TESTS, BY A TEST OF THE JOB'S OWN.
# The app asks for location as it starts, and the question would lie over the screen a test is
# about to tap. Granting it from outside (`simctl privacy … grant`, as screenshots.sh does on a
# simulator that never had the app) does not last here: xcodebuild installs the app again before
# the first test, and the question came up all the same for the first test that started the app.
# Granted before the run, and the record said so: it came up. Granted every two seconds while
# xcodebuild got ready, and the record said so as the first test started: it came up.
# What a tap on the question's own button leaves behind does hold for the rest of a run. So the
# class AAFirstLaunchUITests is run first: it starts the app, taps "Allow While Using App" if the
# question is there, and ends the app. `@@UIRUN first launch:` says what it met, and
# `@@UIRUN location question:` whether a listed test still met the question after it.
# UI_FIRST_LAUNCH=0 in the workflow leaves that start out, for tests that must be the first to
# start the app after an install.
if [ "${UI_FIRST_LAUNCH:-1}" != 0 ] && [ ${#only[@]} -gt 0 ]; then
  only+=("-only-testing:ATCTranscribeUITests/$first_launch")
else
  first_launch=""
fi
python3 ci/scripts/location_record.py "@@UIRUN before the run," "$SIM_UDID" "$bundle_id" || true

rm -f "$reports"/ATCTranscribe-*.ips 2> /dev/null || true

# How a test says that it failed, at the moment it does:
#   …/File.swift:28: error: -[Module.Class testName] : XCTAssertTrue failed - …
#   Test Case '-[Module.Class testName]' exceeded execution time allowance of 5 minutes. …
#   Test Case '-[Module.Class testName]' failed (12.345 seconds).
failure_line="(: error: -\[[A-Za-z0-9_.]+ [A-Za-z0-9_]+\] : )|(^Test Case '-\[[A-Za-z0-9_.]+ [A-Za-z0-9_]+\]' (failed|exceeded execution time allowance))"

failed_so_far() {          # Class/testMethod of every test that has said so, in the order they did
  grep -E "$failure_line" "$log" 2> /dev/null \
    | sed -E "s/^[^[]*-\[([A-Za-z0-9_]+\.)?([A-Za-z0-9_]+) ([A-Za-z0-9_]+)\].*$/\2\/\3/" \
    | awk '!seen[$0]++'
}

# Runs beside xcodebuild, looking at what it has written twice a second, and takes the screen as
# soon as a test says it failed. After the run it would be too late: by then the next test has
# started the app afresh, and at the very end the app is gone and the picture is of the home
# screen.
beside_the_run() {
  local taken=0 name
  while [ ! -e "$out/stop" ] && [ "$taken" -lt "$max_shots" ]; do
    name="$(failed_so_far | sed -n "$((taken + 1))p")"
    if [ -n "$name" ]; then
      taken=$((taken + 1))
      xcrun simctl io "$SIM_UDID" screenshot --type=png "$out/failure-$taken.png" > /dev/null 2>&1
      printf '%s\n' "$name" > "$out/failure-$taken.txt"
    fi
    sleep 0.5
  done
}

# One test at a time on the one simulator. A test that is still going after its allowance is
# stopped by XCTest and counted as failed, and the tests after it still run; xcb.sh stops the
# whole run after UI_RUN_LIMIT_S. Nothing is collected for a failure beyond what is printed here,
# because nothing could be uploaded.
status=0
if [ ${#only[@]} -gt 0 ]; then
  beside_the_run &
  watcher=$!
  CI_SCHEME=CIUITests CI_PER_TEST=1 CI_FIRST_LAUNCH_CLASS="$first_launch" CI_XCB_LIMIT_S="${UI_RUN_LIMIT_S:-1500}" \
    bash ci/scripts/xcb.sh UIRUN test-without-building "${only[@]}" \
      -parallel-testing-enabled NO \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance "$allowance" \
      -maximum-test-execution-time-allowance "$allowance" \
      -collect-test-diagnostics never
  status=$?
  touch "$out/stop"
  wait "$watcher" 2> /dev/null
else
  : > "$log"
  echo "@@UIRUN result: nothing to run exit=0 errors=0 warnings=0 seconds=0"
fi

# ---- the screen of each test that failed, up to UI_FAILURE_SHOTS of them -----------------------
shots=0
n=1
while [ -s "$out/failure-$n.png" ]; do
  shot=ui-after-failure
  [ "$n" -eq 1 ] || shot="ui-after-failure-$n"
  bash ci/scripts/shot.sh "$shot" "test=$(cat "$out/failure-$n.txt") taken=as-the-test-said-it-failed" "$out/failure-$n.png" \
    && shots=$((shots + 1))
  n=$((n + 1))
done
if [ "$status" -ne 0 ]; then
  # Nothing said it failed while it ran (the run would not start, or was stopped): the screen now.
  [ "$shots" -gt 0 ] || bash ci/scripts/shot.sh ui-after-failure "test=none taken=after-the-run" || true
  sleep 5                                     # a crash report takes a moment to be written
  count="$(ls "$reports"/ATCTranscribe-*.ips 2> /dev/null | wc -l | tr -d ' ')"
  if [ "$count" -gt 0 ]; then
    [ "$count" -eq 1 ] || echo "@@CRASH name=ui-tests the app left $count crash reports; this is the newest"
    python3 ci/scripts/crash_summary.py ui-tests "$reports" || true
  fi
fi

# xcodebuild is content to run nothing for a name it does not know. A misspelt line in
# ci/ui-only-testing.txt must not pass for a test that passed.
for name in "${asked[@]}"; do
  IFS=/ read -r target class method <<< "$name"
  method="${method%()}"
  if [ "$target" != ATCTranscribeUITests ] || [ -z "$class" ]; then
    echo "@@UIRUN missing: $name is not of the form ATCTranscribeUITests/<Class> or ATCTranscribeUITests/<Class>/<testMethod>"
    [ "$status" -ne 0 ] || status=1
    continue
  fi
  if ! grep -Eq "^Test Case '-\[([A-Za-z0-9_]+\.)?$class ${method:-[^]]+}\]' " "$log" 2> /dev/null; then
    echo "@@UIRUN missing: $name ran no test (misspelt, not in the UI-test target, or in a file that ci/ui-exclude.txt leaves out?)"
    [ "$status" -ne 0 ] || status=1
  fi
done

python3 ci/scripts/location_record.py "@@UIRUN after the run," "$SIM_UDID" "$bundle_id" || true
exit "$status"
