#!/bin/bash
# One xcodebuild call, its whole output kept in a file, and only a summary sent to the job log.
#
#   xcb.sh LABEL <xcodebuild action and further arguments>
#
# CI_SCHEME chooses the scheme: the project's own `ATCTranscribe` unless set (prepare.sh adds
# `CIUnitTests`, the app and the unit tests without the UI tests).
# The summary lines start with `@@LABEL` (see summarize.py). The exit status is xcodebuild's own.
set -uo pipefail

label="$1"; shift
log="$RUNNER_TEMP/xcodebuild-$label.log"
started=$(date +%s)

common=(-project ios/ATCTranscribe.xcodeproj -scheme "${CI_SCHEME:-ATCTranscribe}"
        -clonedSourcePackagesDirPath "$CI_SPM"
        -skipPackagePluginValidation -skipMacroValidation)

if [ "${1:-}" = "-resolvePackageDependencies" ]; then
  xcodebuild "${common[@]}" "$@" > "$log" 2>&1 &
else
  # -IDEBuildingContinueBuildingAfterErrors: go on past the first file that fails, so that one run
  # lists the errors of every file and not only of the first.
  xcodebuild "${common[@]}" \
    -destination "platform=iOS Simulator,id=$SIM_UDID" \
    -derivedDataPath "$CI_DD" \
    -IDEBuildingContinueBuildingAfterErrors=YES \
    CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO \
    "$@" > "$log" 2>&1 &
fi
pid=$!

# A line a minute, so a long build is visibly alive.
ticks=0
while kill -0 "$pid" 2> /dev/null; do
  sleep 5
  ticks=$((ticks + 1))
  if [ $((ticks % 12)) -eq 0 ]; then
    echo "… $label: $(( $(date +%s) - started )) s, $(wc -l < "$log" | tr -d ' ') lines of output"
  fi
done
wait "$pid"
status=$?

python3 ci/scripts/summarize.py "$label" "$log" "$status" "$(( $(date +%s) - started ))"

# Which package versions were resolved. The project is generated, so there is no Package.resolved
# in git and this job takes the newest versions the project's rules allow.
if [ "$label" = PKG ]; then
  python3 - ios/ATCTranscribe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved << 'PY' || true
import json, sys
try:
    pins = json.load(open(sys.argv[1])).get("pins", [])
except OSError:
    pins = []
    print("@@PKG no Package.resolved was written")
for pin in pins:
    state = pin.get("state", {})
    print(f"@@PKG {pin.get('identity')} {state.get('version') or state.get('branch') or ''} {state.get('revision', '')[:12]}")
PY
fi
exit "$status"
