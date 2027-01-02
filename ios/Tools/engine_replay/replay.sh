#!/bin/bash
# Plays recordings from a test build of Obelisk through this checkout's engine listener. See README.md.
#   bash ios/Tools/engine_replay/replay.sh [--windows] <recording folder, folder of recordings, or zip file> ...
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$here/../../ATCTranscribe"
out="${TMPDIR:-/tmp}/obelisk-engine-replay"
mkdir -p "$out"
sources=("$here"/*.swift "$app"/Models/{PowerplantSpec,AircraftProfile,EngineRecording,EngineFlightReport}.swift "$app"/Core/Features.swift "$app"/UI/MagCheckGuide.swift)
for f in "$app"/Powerplant/*.swift; do
  case "$(basename "$f")" in EngineMicCapture.swift|SystemDeviceConditions.swift) ;; *) sources+=("$f") ;; esac
done
# The checkout is part of the name, so that two of them do not use each other's program.
tool="$out/replay-$(printf '%s\n' "${sources[@]}" | shasum | cut -c1-12)"
newest="$(ls -t "${sources[@]}" | head -1)"
if [ ! -x "$tool" ] || [ "$newest" -nt "$tool" ]; then
  # Under another name first: when a source is saved in these seconds, swiftc stops, but it leaves a program of the old one behind.
  swiftc -O -swift-version 5 -DOBELISK_ENGINE_LISTENER -DOBELISK_ENGINE_RECORDER -module-name EngineReplayTool -o "$tool.new" "${sources[@]}"
  mv -f "$tool.new" "$tool"
fi
exec "$tool" "$@"
