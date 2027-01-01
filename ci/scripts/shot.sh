#!/bin/bash
# Print a picture of the simulator's screen to the job log:
#
#   shot.sh NAME ["words for its @@SHOT line"] [PICTURE.png]
#
# Without a picture, the screen as it is now is taken. The lines are the same as screenshots.sh
# writes, so that ci/results.py reads them back the same way: a `@@SHOT name=NAME …` line with the
# sizes and the SHA-256, then the JPEG in base64 between
#
#     =====BEGIN-SHOT <name>=====
#     =====END-SHOT <name>=====
set -uo pipefail

name="$1"
words="${2:-}"
out="$RUNNER_TEMP/shots"
mkdir -p "$out"
png="${3:-$out/$name.png}"; jpg="$out/$name.jpg"

if [ -z "${3:-}" ]; then
  xcrun simctl io "$SIM_UDID" screenshot --type=png "$png" > /dev/null 2>&1
fi
if [ -s "$png" ] \
   && sips -Z "$SHOT_MAX_PX" -s format jpeg -s formatOptions "$SHOT_JPEG_QUALITY" "$png" --out "$jpg" > /dev/null 2>&1; then
  full="$(sips -g pixelWidth -g pixelHeight "$png" | awk '/pixel/ {printf "%s%s", sep, $2; sep="x"}')"
  small="$(sips -g pixelWidth -g pixelHeight "$jpg" | awk '/pixel/ {printf "%s%s", sep, $2; sep="x"}')"
  echo "@@SHOT name=$name${words:+ $words} screen=$full jpeg=$small bytes=$(stat -f %z "$jpg") sha256=$(shasum -a 256 "$jpg" | cut -d' ' -f1)"
  echo "=====BEGIN-SHOT $name====="
  base64 -b 120 -i "$jpg"
  echo "=====END-SHOT $name====="
else
  echo "@@SHOT name=$name${words:+ $words} no screenshot could be taken"
  exit 1
fi
