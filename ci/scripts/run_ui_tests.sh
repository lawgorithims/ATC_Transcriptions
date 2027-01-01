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
# When the run did not succeed, the simulator's screen right after it follows as the screenshot
# `ui-after-failure` (no artifact is uploaded; see shot.sh), and a crash of the app, if it left a
# report, as `@@CRASH` lines.
#
# The exit status says whether every listed test ran and passed. The workflow does not let it
# change the colour of the job; it is the `ui-tests-run` of the `@@VERDICT` line.
set -uo pipefail

bundle_id=com.flycommsight.atctranscribe
app="$CI_DD/Build/Products/Debug-iphonesimulator/ATCTranscribe.app"
log="$RUNNER_TEMP/xcodebuild-UIRUN.log"
reports=~/Library/Logs/DiagnosticReports
allowance="${UI_TEST_ALLOWANCE_S:-300}"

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
echo "== simulator: $SIM_NAME ($SIM_OS)"
xcrun simctl bootstatus "$SIM_UDID" -b > "$RUNNER_TEMP/ui-boot.log" 2>&1 \
  || { tail -5 "$RUNNER_TEMP/ui-boot.log"; echo "@@UIRUN the simulator did not boot"; exit 1; }

# LOCATION IS GRANTED BEFOREHAND. The app asks for it as it starts, and the system's question
# would lie over the screen a test is about to tap. Granted the way screenshots.sh does it, and
# for the reason given there: on both sides of an install, and never after an uninstall.
# xcodebuild then installs the same app over this one, which keeps what was granted; the record
# is printed before and after the run so that this can be seen and not only hoped.
xcrun simctl privacy "$SIM_UDID" grant location-always "$bundle_id" > /dev/null 2>&1 || true
xcrun simctl install "$SIM_UDID" "$app" || echo "@@UIRUN the app could not be installed beforehand"
xcrun simctl privacy "$SIM_UDID" grant location-always "$bundle_id" || echo "@@UIRUN location could not be granted beforehand"
sleep 3
python3 ci/scripts/location_record.py "@@UIRUN before the run," "$SIM_UDID" "$bundle_id" || true

rm -f "$reports"/ATCTranscribe-*.ips 2> /dev/null || true

# One test at a time on the one simulator. A test that is still going after its allowance is
# stopped by XCTest and counted as failed, and the tests after it still run; xcb.sh stops the
# whole run after UI_RUN_LIMIT_S. Nothing is collected for a failure beyond what is printed here,
# because nothing could be uploaded.
status=0
if [ ${#only[@]} -gt 0 ]; then
  CI_SCHEME=CIUITests CI_PER_TEST=1 CI_XCB_LIMIT_S="${UI_RUN_LIMIT_S:-1500}" \
    bash ci/scripts/xcb.sh UIRUN test-without-building "${only[@]}" \
      -parallel-testing-enabled NO \
      -test-timeouts-enabled YES \
      -default-test-execution-time-allowance "$allowance" \
      -maximum-test-execution-time-allowance "$allowance" \
      -collect-test-diagnostics never
  status=$?
else
  : > "$log"
  echo "@@UIRUN result: nothing to run exit=0 errors=0 warnings=0 seconds=0"
fi

if [ "$status" -ne 0 ]; then
  # What the screen shows now is what the LAST test left on it, so the line says which that was.
  last="$(grep -E "^Test Case '-\[" "$log" 2> /dev/null | tail -1 \
          | sed -E "s/^Test Case '-\[([A-Za-z0-9_]+\.)?([A-Za-z0-9_]+) ([^]]+)\]' ([a-z]+).*$/\2\/\3(\4)/")"
  bash ci/scripts/shot.sh ui-after-failure "after-the-run last-test=${last:-none}" || true
  sleep 5                                     # a crash report takes a moment to be written
  count="$(ls "$reports"/ATCTranscribe-*.ips 2> /dev/null | wc -l | tr -d ' ')"
  if [ "$count" -gt 0 ]; then
    [ "$count" -eq 1 ] || echo "@@CRASH name=ui-tests the app left $count crash reports; this is the newest"
    python3 ci/scripts/crash_summary.py ui-tests "$reports" || true
  fi
fi

# Did the system's location question come up after all? XCTest writes down every step of a test,
# and many of these tests look for the question's "Allow While Using App" button when the app has
# started, and tap it if it is there. Counted here, with the lines themselves below for reading.
if [ -s "$log" ]; then
  looked="$(grep -c 'for "Allow While Using App" Button to exist' "$log")"
  tapped="$(grep -c 'Tap "Allow While Using App" Button' "$log")"
  alerts="$(grep -ci 'interrupt' "$log")"
  echo "@@UIRUN location question: tests looked for it ${looked:-0} times and had to answer it ${tapped:-0} times; lines that speak of an interruption: ${alerts:-0}"
  echo "::group::what the tests wrote about the location question and about interruptions (first 12 lines)"
  grep -i -e 'Allow While Using App' -e 'interrupt' "$log" | head -12 | cut -c1-240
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
