#!/bin/bash
# Run the UI tests named in ci/ui-only-testing.txt in the simulator, one after another, and say in
# the job log what each of them did. The bundle was built by the step before, through the scheme
# CIUITests that prepare.sh adds.
#
#   @@UIRUN asked for: …
#   @@UIRUN test: passed|failed|skipped|unfinished Class/testMethod seconds=…    one per test method
#   @@UIRUN failure: testMethod: file:line: what XCTest said                      under a failed test
#   @@UIRUN skip: testMethod: file:line: Test skipped - why                       under a skipped one
#   @@UIRUN tests: total=… passed=… failed=… skipped=… unfinished=… seconds=…
#   @@UIRUN result: ** TEST EXECUTE SUCCEEDED ** exit=0 …
#   @@UIRUN location question: …              whether the system asked about location during the run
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

# LOCATION IS GRANTED WHILE XCODEBUILD GETS READY, NOT BEFORE. The app asks for it as it starts,
# and the system's question would lie over the screen a test is about to tap. A grant made before
# the run, the way screenshots.sh makes it (on both sides of an install), does not last here:
# xcodebuild installs the app once more before the first test, and a run that granted only
# beforehand had the question over the first test's screen, with the record a minute earlier
# saying granted. So it is granted beside xcodebuild, again and again until the first test starts
# (see beside_the_run). It is "while using the app" that is granted, which is all the app asks
# for and what a tap on the question's own button leaves on record. The step says at its end
# whether a test met the question all the same: `@@UIRUN location question:`.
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

# Runs beside xcodebuild, looking at what it has written twice a second.
# - Until the first test starts: grants location every two seconds, so that a grant follows
#   xcodebuild's own install of the app, whenever that happens. Not after that: a permission that
#   changes under a running app can end it.
# - When a test says it failed: takes the screen at once. After the run it would be too late; by
#   then the next test has started the app afresh, and at the very end the app is gone and the
#   picture is of the home screen.
beside_the_run() {
  local granting=yes grants=0 ticks=0 taken=0 name
  while [ ! -e "$out/stop" ]; do
    if [ "$granting" = yes ]; then
      if grep -q "^Test Case '-\[" "$log" 2> /dev/null; then
        granting=no
        python3 ci/scripts/location_record.py "@@UIRUN as the first test started," "$SIM_UDID" "$bundle_id" \
          > "$out/record-at-start.txt" 2>&1
      elif [ $((ticks % 4)) -eq 0 ]; then
        xcrun simctl privacy "$SIM_UDID" grant location "$bundle_id" > /dev/null 2>&1 && grants=$((grants + 1))
        echo "$grants" > "$out/grants"
      fi
    fi
    if [ "$taken" -lt "$max_shots" ]; then
      name="$(failed_so_far | sed -n "$((taken + 1))p")"
      if [ -n "$name" ]; then
        taken=$((taken + 1))
        xcrun simctl io "$SIM_UDID" screenshot --type=png "$out/failure-$taken.png" > /dev/null 2>&1
        printf '%s\n' "$name" > "$out/failure-$taken.txt"
      fi
    fi
    ticks=$((ticks + 1))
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
  CI_SCHEME=CIUITests CI_PER_TEST=1 CI_XCB_LIMIT_S="${UI_RUN_LIMIT_S:-1500}" \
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

# ---- did the system's location question come up after all? -------------------------------------
# XCTest writes down every step of a test, and many of these tests look for the question's
# "Allow While Using App" button when the app has started, and tap it if it is there. Counted
# here, with the lines themselves below for reading.
if [ -s "$log" ]; then
  [ ! -s "$out/record-at-start.txt" ] || cat "$out/record-at-start.txt"
  looked="$(grep -c 'for "Allow While Using App" Button to exist' "$log")"
  tapped="$(grep -c 'Tap "Allow While Using App" Button' "$log")"
  met="$(grep -i 'interrupt' "$log" | grep -vc 'Check for interrupting elements affecting')"
  echo "@@UIRUN location question: tests looked for it ${looked:-0} times and had to answer it ${tapped:-0} times;" \
       "XCTest wrote of something in a test's way ${met:-0} times" \
       "(location was granted $(cat "$out/grants" 2> /dev/null || echo 0) times while xcodebuild got ready)"
  echo "::group::what the tests wrote about the location question and about things in their way (first 12 lines)"
  grep -i -e 'Allow While Using App' -e 'use your location' -e 'interrupt' "$log" \
    | grep -v 'Check for interrupting elements affecting' | head -12 | cut -c1-240
  echo "::endgroup::"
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
