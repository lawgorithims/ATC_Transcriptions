#!/bin/bash
# Put stand-ins where the two git-ignored frameworks would be, add the CI-only sources, and
# generate the Xcode project. Nothing here is committed: the app's own files stay as they are in
# the commit being checked, so an error reported in one of them is an error in that commit.
set -euo pipefail
shopt -s nullglob
cd "$GITHUB_WORKSPACE"
work="$RUNNER_TEMP/standins"
mkdir -p "$work"

# ---- MapLibre: the upstream release instead of the app's fork --------------------------------
echo "== MapLibre (upstream release)"
curl -fsSL --retry 4 --retry-delay 5 --retry-all-errors -o "$work/maplibre.zip" "$MAPLIBRE_URL"
echo "$MAPLIBRE_SHA256  $work/maplibre.zip" | shasum -a 256 -c -
rm -rf "$work/maplibre" ios/Vendor/MapLibre.xcframework
unzip -q "$work/maplibre.zip" -d "$work/maplibre"
found=$(find "$work/maplibre" -maxdepth 3 -type d -name MapLibre.xcframework | head -1)
[ -n "$found" ] || { echo "@@PREP the archive holds no MapLibre.xcframework"; exit 1; }
mv "$found" ios/Vendor/MapLibre.xcframework
slices=$(cd ios/Vendor/MapLibre.xcframework && ls -d */ | tr -d '/' | tr '\n' ' ')
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
  ios/Vendor/MapLibre.xcframework/ios-arm64_x86_64-simulator/MapLibre.framework/Info.plist 2>/dev/null || echo unknown)
echo "@@PREP maplibre stand-in version=$version slices=$slices"

# ---- llama: nothing in its place; the project stops asking for it ----------------------------
python3 ci/scripts/strip_llama.py ios/project.yml

# ---- a scheme for the unit tests alone -------------------------------------------------------
python3 ci/scripts/add_ci_scheme.py ios/project.yml

# ---- CI-only sources -------------------------------------------------------------------------
# ci/shims/app/*.swift   -> the app target   (declarations the stand-in MapLibre lacks)
# ci/shims/tests/*.swift -> the unit tests   (the Metal probe)
copy_sources() {            # copy_sources <from> <to>
  local from="$1" to="$2" files=("$1"/*.swift)
  [ ${#files[@]} -gt 0 ] || { echo "@@PREP no CI-only sources in $from"; return 0; }
  mkdir -p "$to"
  cp "${files[@]}" "$to/"
  for f in "${files[@]}"; do echo "@@PREP added $to/$(basename "$f")"; done
}
copy_sources ci/shims/app ios/ATCTranscribe/CIOnly
copy_sources ci/shims/tests ios/ATCTranscribeTests/CIOnly

# ---- folders the project refers to -----------------------------------------------------------
# All of them are tracked with at least a .gitkeep; this is for the day one is not.
for folder in Models DemoClips knowledge airport_configs airports nav lz terrain gps glyphs basemap; do
  [ -d "ios/ATCTranscribe/Resources/$folder" ] || { mkdir -p "ios/ATCTranscribe/Resources/$folder"; echo "@@PREP made empty Resources/$folder"; }
done

# ---- project ---------------------------------------------------------------------------------
echo "== xcodegen"
(cd ios && xcodegen generate)

# What this job changed in the checkout. Anything else listed here is a surprise.
git status --short | sed 's/^/@@PREP tree: /'
echo "@@PREP done"
