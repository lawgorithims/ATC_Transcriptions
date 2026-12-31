#!/bin/bash
# Pick an Xcode and a simulator that exist on this runner, and install xcodegen.
# What it chooses is written to $GITHUB_ENV for the later steps.
set -euo pipefail

echo "@@ENV runner=${RUNNER_OS:-?}/${RUNNER_ARCH:-?} image=${ImageOS:-?} ${ImageVersion:-?}"
echo "@@ENV macos=$(sw_vers -productVersion) cpus=$(sysctl -n hw.ncpu) memory-gb=$(( $(sysctl -n hw.memsize) / 1073741824 ))"

# ---- Xcode -----------------------------------------------------------------------------------
echo "== Xcodes on this runner"
ls -d /Applications/Xcode*.app 2>/dev/null || true
if [ -n "${XCODE_PREFERENCE:-}" ]; then
  best=""; best_version=""
  for app in /Applications/Xcode*.app; do
    [ -L "$app" ] && continue                                   # the short names are links to these
    case "$app" in *[Bb]eta*|*Candidate*) continue ;; esac
    version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/version.plist" 2>/dev/null || true)
    case "$version" in "${XCODE_PREFERENCE}"*) ;; *) continue ;; esac
    if [ -z "$best" ] || [ "$(printf '%s\n%s\n' "$best_version" "$version" | sort -V | tail -1)" != "$best_version" ]; then
      best="$app"; best_version="$version"
    fi
  done
  if [ -n "$best" ]; then
    export DEVELOPER_DIR="$best/Contents/Developer"
    echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"
  else
    echo "@@ENV no Xcode ${XCODE_PREFERENCE}x here; using the runner's default"
  fi
fi
echo "@@ENV xcode=$(xcodebuild -version | tr '\n' ' ') path=$(xcode-select -p 2>/dev/null || true) developer-dir=${DEVELOPER_DIR:-default}"
echo "@@ENV simulator-sdk=$(xcrun --sdk iphonesimulator --show-sdk-version) swift=$(xcrun swift --version 2>&1 | head -1)"

# ---- Metal compiler --------------------------------------------------------------------------
# Newer Xcodes ship the Metal compiler as a separate component. The app has .metal sources.
if xcrun -sdk iphonesimulator metal --version > /tmp/metal-version.txt 2>&1; then
  echo "@@ENV metal-compiler=$(head -1 /tmp/metal-version.txt)"
else
  echo "@@ENV metal-compiler=missing ($(head -1 /tmp/metal-version.txt)); downloading the component"
  xcodebuild -downloadComponent MetalToolchain
  echo "@@ENV metal-compiler=$(xcrun -sdk iphonesimulator metal --version 2>&1 | head -1)"
fi

# ---- xcodegen --------------------------------------------------------------------------------
if ! command -v xcodegen > /dev/null; then
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1 brew install xcodegen
fi
echo "@@ENV xcodegen=$(xcodegen --version 2>&1 | tail -1)"

# ---- simulator -------------------------------------------------------------------------------
echo "== simulator runtimes"
xcrun simctl list runtimes
echo "== simulators"
xcrun simctl list devices available
python3 ci/scripts/pick_sim.py | tee "$RUNNER_TEMP/sim.env" >> "$GITHUB_ENV"
# A cold boot takes minutes here. Start it now, without waiting, so it happens during the build.
udid="$(sed -n 's/^SIM_UDID=//p' "$RUNNER_TEMP/sim.env")"
xcrun simctl boot "$udid" > /dev/null 2>&1 || true

# ---- where the build puts things, and which files this push changed ---------------------------
{
  echo "CI_DD=$RUNNER_TEMP/dd"
  echo "CI_SPM=$RUNNER_TEMP/spm"
  echo "CI_CHANGED_FILES=$RUNNER_TEMP/changed-files.txt"
} >> "$GITHUB_ENV"
# "Changed" means: differs under ios/ from BASE_COMMIT, the commit the branch being checked is
# stacked on. Errors in those files are marked and their warnings are printed. Without a usable
# BASE_COMMIT it means: changed by the newest commit.
changed="$RUNNER_TEMP/changed-files.txt"
if [ -n "${BASE_COMMIT:-}" ] && git fetch --quiet --depth=1 origin "$BASE_COMMIT" 2> /dev/null \
   && git diff --name-only "$BASE_COMMIT" HEAD -- ios > "$changed" 2> /dev/null; then
  against="base ${BASE_COMMIT:0:7}"
else
  git diff --name-only HEAD^1 HEAD -- ios > "$changed" 2> /dev/null || : > "$changed"
  against="the previous commit"
fi
echo "@@ENV commit=$(git rev-parse --short HEAD) parents=$(git log -1 --format=%p) files under ios/ that differ from $against: $(wc -l < "$changed" | tr -d ' ')"
head -80 "$changed" | sed 's/^/@@ENV changed: /'
