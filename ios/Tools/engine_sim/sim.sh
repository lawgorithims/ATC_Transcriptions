#!/bin/bash
# Flies simulated airplanes with this checkout's engine listener and says what it noticed. See README.md.
#   bash ios/Tools/engine_sim/sim.sh [--flights 400] [--first 900000] [--faults all] ...      --help shows all options
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$here/../../ATCTranscribe"
out="${TMPDIR:-/tmp}/obelisk-engine-sim"
folder="$out/lines"
jobs=$(( $(sysctl -n hw.ncpu) - 2 ))
[ "$jobs" -gt 0 ] || jobs=1
counts=true
options=()
fail() { echo "$1. --help shows all options." >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --jobs) jobs="${2-}"; [[ "$jobs" =~ ^[1-9][0-9]*$ ]] || fail "--jobs needs a number from 1 on"; shift 2 ;;
    --lines) folder="${2-}"; [ -n "$folder" ] || fail "--lines needs a folder"; shift 2 ;;
    --looks) counts=false; options+=("$1"); shift ;;
    *) options+=("$1"); shift ;;
  esac
done
mkdir -p "$out" "$folder"

sources=("$here"/*.swift "$app/Models/PowerplantSpec.swift")
for name in CrankComb EngineDisplayFrame EngineFlightWatch EngineLook EngineSoundPipeline EngineSpectrum EngineWatch \
            LookCompare LookList RPMDips RPMFinder RPMTracker RoughnessFeatures SlowLoss; do sources+=("$app/Powerplant/$name.swift"); done
# The code is part of the name: a run that is under way keeps its program when the code changes, and no run takes the program of another checkout.
tool="$out/sim-$(cat "${sources[@]}" | shasum | cut -c1-12)"
if [ ! -x "$tool" ]; then
  echo "Compiling, which takes about half a minute." >&2
  swiftc -O -wmo -swift-version 5 -module-name EngineSimTool -o "$tool.$$" "${sources[@]}"
  mv -f "$tool.$$" "$tool"
fi
case " ${options[*]-} " in *" --help "*) exec "$tool" --help ;; esac
"$tool" --check ${options[@]+"${options[@]}"}           # says what is wrong with them once, and not in each process

lines="$folder/$(date '+%Y-%m-%d_%H.%M.%S')_$$.jsonl"
pids=() parts=()
# Whoever stops it still gets the summary of the flights until then.
trap 'kill ${pids[@]+"${pids[@]}"} 2> /dev/null || true' EXIT INT TERM
for (( i = 0; i < jobs; i++ )); do
  "$tool" ${options[@]+"${options[@]}"} --part $i --parts $jobs > "$lines.$i" &
  pids+=($!) parts+=("$lines.$i")
done
if $counts && [ -t 2 ]; then
  while kill -0 "${pids[@]}" 2> /dev/null; do printf '\r%d flights' "$(cat "${parts[@]}" | wc -l)" >&2; sleep 1 || true; done      # Ctrl-C ends the sleep too
  printf '\r\033[K' >&2
fi
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
wait
pids=()
# One line of each in turn is the order of the numbers.
paste -d '\n' "${parts[@]}" | grep . > "$lines" || true
rm -f "${parts[@]}"
python3 "$here/summary.py" "$lines"
echo "The lines of these flights: $lines"
[ $failed = 0 ] || echo "Some flights are missing, because a process was stopped or stopped by itself." >&2
exit $failed
