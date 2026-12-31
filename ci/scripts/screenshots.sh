#!/bin/bash
# Launch the built app in the simulator as ci/screenshots.txt says and print each screen to the log.
#
# No artifact is uploaded. A screenshot is scaled down, made a JPEG, and written as base64 between
#
#     =====BEGIN-SHOT <name>=====
#     =====END-SHOT <name>=====
#
# with a `@@SHOT` line before it that carries its size and SHA-256. ci/results.py reads them back.
set -uo pipefail

bundle_id=com.flycommsight.atctranscribe
app="$CI_DD/Build/Products/Debug-iphonesimulator/ATCTranscribe.app"
out="$RUNNER_TEMP/shots"
mkdir -p "$out"
failures=0

[ -d "$app" ] || { echo "@@SHOT no built app at ${app#"$RUNNER_TEMP"/}"; exit 1; }

# Says whether Metal exists on the machine itself; the simulator draws through it.
cat > "$out/host-metal.swift" << 'SWIFT'
import Metal
if let device = MTLCreateSystemDefaultDevice() {
    print("device=\(device.name) unified-memory=\(device.hasUnifiedMemory) low-power=\(device.isLowPower)")
} else {
    print("device=nil")
}
SWIFT
echo "@@METAL host: $(xcrun --sdk macosx swift "$out/host-metal.swift" 2>&1 | tail -1)"

echo "== boot $SIM_NAME ($SIM_OS)"
xcrun simctl bootstatus "$SIM_UDID" -b > "$out/boot.log" 2>&1 || { tail -5 "$out/boot.log"; echo "@@SHOT the simulator did not boot"; exit 1; }
# LOCATION IS GRANTED BEFOREHAND, AND THE APP IS NOT UNINSTALLED FIRST. A run in which this step
# came after the unit tests, and began by uninstalling the copy of the app they had left, produced
# a black map behind the system's location question: the grant that followed the reinstall did not
# hold. A black map is also what a renderer that draws nothing looks like, so that must not happen
# quietly. This step therefore runs before anything else has put the app on the simulator, grants
# on both sides of the install as the project's own screenshot scripts do, and prints what the
# simulator has on record for the app.
xcrun simctl privacy "$SIM_UDID" grant location-always "$bundle_id" > /dev/null 2>&1 || true
xcrun simctl install "$SIM_UDID" "$app" || { echo "@@SHOT the app could not be installed"; exit 1; }
xcrun simctl privacy "$SIM_UDID" grant location-always "$bundle_id" || echo "@@SHOT could not grant location beforehand"
sleep 3
python3 - "$HOME/Library/Developer/CoreSimulator/Devices/$SIM_UDID/data/Library/Caches/locationd/clients.plist" "$bundle_id" << 'PY' || true
import plistlib, sys
path, bundle = sys.argv[1], sys.argv[2]
try:
    with open(path, "rb") as f:
        clients = plistlib.load(f)
except Exception as e:                       # the file's place is not a promise; say so and go on
    print(f"@@SHOT location record: not readable ({type(e).__name__})")
    sys.exit(0)
found = {k: v for k, v in clients.items() if bundle in k and isinstance(v, dict)}
if not found:
    print("@@SHOT location record: none for the app (expect the system's question over the first shot)")
for key, value in found.items():
    fields = {k: value[k] for k in sorted(value) if "uthoriz" in k}
    print(f"@@SHOT location record: {key} {fields}")
PY

# The list is read on descriptor 3, so nothing started in the loop can swallow the rest of it.
while IFS='|' read -r -u 3 name wait_s arguments detail || [ -n "${name:-}" ]; do
  name="$(printf '%s' "${name%%#*}" | tr -d '[:space:]')"
  [ -n "$name" ] || continue
  wait_s="$(printf '%s' "${wait_s:-45}" | tr -d '[:space:]')"
  # shellcheck disable=SC2206   # the arguments are meant to be split on spaces
  args=(${arguments:-})

  echo "== $name: launch, wait ${wait_s}s"
  xcrun simctl terminate "$SIM_UDID" "$bundle_id" > /dev/null 2>&1 || true
  rm -f ~/Library/Logs/DiagnosticReports/ATCTranscribe-*.ips 2> /dev/null || true
  if ! xcrun simctl launch --stdout="$out/$name.stdout" --stderr="$out/$name.stderr" \
        "$SIM_UDID" "$bundle_id" ${args[@]+"${args[@]}"} > "$out/$name.launch" 2>&1; then
    echo "@@SHOT name=$name launch failed: $(tail -1 "$out/$name.launch")"
    failures=$((failures + 1))
    continue
  fi
  pid="$(sed -n 's/.*: \([0-9][0-9]*\)$/\1/p' "$out/$name.launch" | tail -1)"
  sleep "$wait_s"

  alive=no
  if [ -n "$pid" ] && kill -0 "$pid" 2> /dev/null; then alive=yes; fi

  png="$out/$name.png"; jpg="$out/$name.jpg"
  if xcrun simctl io "$SIM_UDID" screenshot --type=png "$png" > /dev/null 2>&1 \
     && sips -Z "$SHOT_MAX_PX" -s format jpeg -s formatOptions "$SHOT_JPEG_QUALITY" "$png" --out "$jpg" > /dev/null 2>&1; then
    full="$(sips -g pixelWidth -g pixelHeight "$png" | awk '/pixel/ {printf "%s%s", sep, $2; sep="x"}')"
    small="$(sips -g pixelWidth -g pixelHeight "$jpg" | awk '/pixel/ {printf "%s%s", sep, $2; sep="x"}')"
    echo "@@SHOT name=$name app-alive=$alive pid=${pid:-?} screen=$full jpeg=$small bytes=$(stat -f %z "$jpg") sha256=$(shasum -a 256 "$jpg" | cut -d' ' -f1)"
    echo "=====BEGIN-SHOT $name====="
    base64 -b 120 -i "$jpg"
    echo "=====END-SHOT $name====="
  else
    echo "@@SHOT name=$name app-alive=$alive no screenshot could be taken"
    failures=$((failures + 1))
  fi

  # An optional fourth field, `crop X Y WIDTH HEIGHT`: that rectangle of the same screenshot at full
  # resolution, as a second picture named <name>-detail. For what the scaled-down screen blurs.
  # shellcheck disable=SC2086   # the field is meant to be split on spaces
  set -- ${detail:-}
  if [ "${1:-}" = crop ] && [ $# -eq 5 ]; then
    cut="$out/$name-detail.jpg"
    if [ -f "$png" ] && how="$(bash ci/scripts/crop.sh "$png" "$cut" "$2" "$3" "$4" "$5" "$SHOT_JPEG_QUALITY")"; then
      size="$(sips -g pixelWidth -g pixelHeight "$cut" | awk '/pixel/ {printf "%s%s", sep, $2; sep="x"}')"
      echo "@@SHOT name=$name-detail region=x$2,y$3,${4}x$5 of the ${full:-?} screen, cut with $how jpeg=$size bytes=$(stat -f %z "$cut") sha256=$(shasum -a 256 "$cut" | cut -d' ' -f1)"
      echo "=====BEGIN-SHOT $name-detail====="
      base64 -b 120 -i "$cut"
      echo "=====END-SHOT $name-detail====="
    else
      echo "@@SHOT name=$name-detail the region could not be cut out"
      failures=$((failures + 1))
    fi
  elif [ $# -gt 0 ]; then
    echo "@@SHOT name=$name the fourth field is not understood: ${detail:-}"
  fi

  if [ "$alive" = no ]; then
    failures=$((failures + 1))
    sleep 8                                   # a crash report takes a moment to be written
    python3 ci/scripts/crash_summary.py "$name" ~/Library/Logs/DiagnosticReports || true
  fi
  for stream in stdout stderr; do
    if [ -s "$out/$name.$stream" ]; then
      echo "::group::$name: the app's $stream, last 25 lines of $(wc -l < "$out/$name.$stream" | tr -d ' ')"
      tail -25 "$out/$name.$stream" | cut -c1-400
      echo "::endgroup::"
    fi
  done
  xcrun simctl terminate "$SIM_UDID" "$bundle_id" > /dev/null 2>&1 || true
done 3< ci/screenshots.txt

# Leave nothing behind for the unit tests, which run next on the same simulator: they get their own
# fresh copy of the app. The simulator stays booted for them.
xcrun simctl uninstall "$SIM_UDID" "$bundle_id" > /dev/null 2>&1 || true
echo "@@SHOT done failures=$failures"
[ "$failures" -eq 0 ]
