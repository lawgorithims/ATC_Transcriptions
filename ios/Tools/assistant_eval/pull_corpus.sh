#!/usr/bin/env bash
# Copies the FAR/AIM the Obelisk app downloaded in the booted simulator into
# ios/Tools/assistant_eval/corpus/, where ReferenceRetrievalGoldenTests reads it.
#
# The corpus is derived from FAA / eCFR downloads and is not checked in (see .gitignore).
# Download the AIM and the FAR parts in the app first (Plates › FAR/AIM), then run:
#     bash ios/Tools/assistant_eval/pull_corpus.sh [simulator-udid]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
device="${1:-booted}"
container="$(xcrun simctl get_app_container "$device" com.flycommsight.atctranscribe data)"
src="$container/Library/Application Support/faraim"
[ -f "$src/aim_html/index.json" ] || { echo "No AIM text edition in $src — download it in the app first." >&2; exit 1; }
out="$here/corpus"
rm -rf "$out"; mkdir -p "$out/aim_html"
cp "$src"/cfr-*.json "$out/"
cp "$src/aim_html/index.json" "$out/aim_html/"
echo "Corpus: $(ls "$out" | grep -c '^cfr-') FAR parts + AIM text → $out"
