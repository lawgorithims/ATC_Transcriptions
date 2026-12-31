#!/bin/bash
# Run the unit tests named in ci/only-testing.txt, and CI's own Metal probe, on the simulator.
set -uo pipefail

only=()
while IFS= read -r line || [ -n "$line" ]; do
  line="${line%%#*}"                                   # comments
  line="$(printf '%s' "$line" | tr -d '[:space:]')"
  [ -n "$line" ] && only+=("-only-testing:$line")
done < ci/only-testing.txt
# The probe is copied into the test target by prepare.sh. It always runs: it is how this job says
# what Metal the simulator has.
only+=("-only-testing:ATCTranscribeTests/CIMetalProbeTests")
echo "@@RUN asked for: ${only[*]}"

# xcodebuild hands TEST_RUNNER_<NAME> to the tests as <NAME>.
export TEST_RUNNER_CI_PROBE_OUT="$RUNNER_TEMP/metal-probe.txt"
rm -f "$TEST_RUNNER_CI_PROBE_OUT"

CI_SCHEME=CIUnitTests bash ci/scripts/xcb.sh RUN test-without-building "${only[@]}" \
  -parallel-testing-enabled NO -resultBundlePath "$RUNNER_TEMP/unit-$$.xcresult"
status=$?

if [ -s "$TEST_RUNNER_CI_PROBE_OUT" ]; then
  sed 's/^CI-METAL /@@METAL simulator: /' "$TEST_RUNNER_CI_PROBE_OUT"
else
  echo "@@METAL simulator: the probe wrote nothing (did CIMetalProbeTests run?)"
fi
exit "$status"
