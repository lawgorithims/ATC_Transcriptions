#!/bin/bash
# Put stand-ins where the two git-ignored frameworks would be, add the CI-only sources, and
# generate the Xcode project. Nothing here is committed: the app's own files stay as they are in
# the commit being checked, so an error reported in one of them is an error in that commit.
# (One exception, and only when UI tests are to be run: the files of the UI tests that
# ci/ui-exclude.txt names are left out. The job says which.)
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

# ---- schemes for the unit tests alone and for the UI tests alone -----------------------------
python3 ci/scripts/add_ci_scheme.py ios/project.yml

# ---- UI tests: are any to be run, and which of their files are left out then ------------------
# With nothing in ci/ui-only-testing.txt the UI tests are compiled as they are in the commit and
# not run. With something in it, the files named in ci/ui-exclude.txt are deleted from THIS
# CHECKOUT (never from the repository) before the project is generated, so that one file that does
# not compile cannot keep the listed tests from running.
ui_asked=$(bash ci/scripts/list.sh ci/ui-only-testing.txt | wc -l | tr -d ' ')
echo "CI_UI_TESTS=$ui_asked" >> "$GITHUB_ENV"
if [ "$ui_asked" -eq 0 ]; then
  echo "@@PREP ui tests: none named in ci/ui-only-testing.txt; they are compiled and not run"
else
  echo "@@PREP ui tests: $ui_asked named in ci/ui-only-testing.txt; they are run after the unit tests"
  while IFS= read -r entry; do
    entry="${entry#ios/ATCTranscribeUITests/}"
    case "$entry" in
      /*|..|../*|*/..|*/../*) echo "@@PREP ui-exclude: '$entry' is not a path under ios/ATCTranscribeUITests/; not touched"; continue ;;
    esac
    if [ -f "ios/ATCTranscribeUITests/$entry" ]; then
      rm -f "ios/ATCTranscribeUITests/$entry"
      echo "@@PREP ui-exclude: ios/ATCTranscribeUITests/$entry left out of this job's checkout"
    else
      echo "@@PREP ui-exclude: ios/ATCTranscribeUITests/$entry is not there (misspelt in ci/ui-exclude.txt, or gone from the branch)"
    fi
  done < <(bash ci/scripts/list.sh ci/ui-exclude.txt)
fi

# ---- a switch for trying a change to this job quickly ----------------------------------------
# While ci/fast.txt exists the screenshots and the unit tests are left out. Such a run is never
# green: see the Verdict step of the workflow.
if [ -e ci/fast.txt ]; then
  echo "CI_FAST=1" >> "$GITHUB_ENV"
  echo "@@PREP ci/fast.txt is there: no screenshots and no unit tests in this run, and it will not be green"
fi

# ---- CI-only sources -------------------------------------------------------------------------
# ci/shims/app/*.swift     -> the app target   (declarations the stand-in MapLibre lacks)
# ci/shims/tests/*.swift   -> the unit tests   (the Metal probe)
# ci/shims/uitests/*.swift -> the UI tests, and only when some are to be run (the first launch,
#                             see run_ui_tests.sh); otherwise they are compiled as they are
copy_sources() {            # copy_sources <from> <to>
  local from="$1" to="$2" files=("$1"/*.swift)
  [ ${#files[@]} -gt 0 ] || { echo "@@PREP no CI-only sources in $from"; return 0; }
  mkdir -p "$to"
  cp "${files[@]}" "$to/"
  for f in "${files[@]}"; do echo "@@PREP added $to/$(basename "$f")"; done
}
copy_sources ci/shims/app ios/ATCTranscribe/CIOnly
copy_sources ci/shims/tests ios/ATCTranscribeTests/CIOnly
[ "$ui_asked" -eq 0 ] || copy_sources ci/shims/uitests ios/ATCTranscribeUITests/CIOnly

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
