# CI for a scratch branch

The iOS app does not build from a clean clone: it links two frameworks that are built locally and
git-ignored (`ios/Vendor/MapLibre.xcframework`, a fork of MapLibre Native, and
`ios/Vendor/llama.xcframework`). `.github/workflows/flight3d-ci.yml` builds it anyway on a macOS
runner, with stand-ins, to answer one question about a commit: **does it compile?** Then two smaller
ones: do a few unit tests pass, and what does the screen show.

This folder and that workflow exist only on the scratch branch the workflow names. They are not
meant to be merged anywhere.

## What the job does

1. Picks an Xcode and a simulator that exist on the runner, installs xcodegen (`scripts/toolchain.sh`).
2. Puts the stand-ins in place and generates the project (`scripts/prepare.sh`):
   - **MapLibre**: the upstream iOS release named in the workflow's `MAPLIBRE_URL`, checked against
     `MAPLIBRE_SHA256`. It is not the fork. The fork changes none of the public Objective-C
     headers (its delta is in the C++ core and two `.mm` files), so code that compiles here
     compiles against the fork. What the map *draws* is upstream's, with no globe. The release is
     slightly older than the fork's base and lacks two members added upstream since
     (`MLNMapOptions.fastPFOREnabled` and `nearClippedProjectionMatrix` of the custom-layer
     drawing context); the app uses neither.
   - **llama**: nothing. Its entries are taken out of `project.yml` for the job; the code that uses
     it is behind `#if canImport(llama)`.
   - **CI-only sources**: `shims/app/*.swift` are copied into the app target and
     `shims/tests/*.swift` into the unit tests. `shims/app` is where a declaration would go if the
     app ever used something only the fork has. It is empty when nothing is needed.
   - **A scheme of its own**, `CIUnitTests`: the app and its unit tests, without the UI tests, so
     that a UI test that does not compile cannot keep the unit tests from running.
   - No source file of the app or its tests is edited; `ios/project.yml` is, as said above, and
     only in the job's own checkout. The job prints `git status` after this step to show it.
3. Builds the app for the simulator (`scripts/xcb.sh`). Swift and Metal sources alike.
4. Installs the app in the simulator, starts it once for every line of `screenshots.txt`, and prints
   the screen (`scripts/screenshots.sh`).
5. Compiles every unit test, then runs the ones listed in `only-testing.txt` plus
   `CIMetalProbeTests`, which says what Metal the simulator has (`scripts/run_tests.sh`).
6. Compiles the UI tests. They are never run.

The job is red when step 3 or 5 fails. Steps 4 and 6 are reported in the `@@VERDICT` line and do not
change the colour.

Files under `ios/` that differ from the workflow's `BASE_COMMIT` count as *changed*: an error in one
is marked `(changed)`, and warnings are printed for those files only.

## Reading a run

The job uploads no artifacts and uses no caches. Everything it has to say is in the log:

- lines that start with `@@` — `@@ENV`, `@@PREP`, `@@APP` (the app), `@@TESTS` (compiling the unit
  tests), `@@RUN` (running them), `@@METAL`, `@@SHOT`, `@@CRASH`, `@@UITESTS`, `@@VERDICT`.
  Compiler errors are `@@APP error: path:line:col: error: message`, paths relative to the repository.
- screenshots, as JPEG in base64 between `=====BEGIN-SHOT <name>=====` and `=====END-SHOT <name>=====`.

`python3 ci/results.py [run-id] [folder]` waits for the run, prints the `@@` lines and writes the
screenshots to files. By hand:

    gh run view <run-id> --log | cut -f3- | sed -E 's/^[^ ]*Z //' | grep '^@@'

    gh run view <run-id> --log | cut -f3- | sed -E 's/^[^ ]*Z //' \
      | sed -n '/^=====BEGIN-SHOT map-baseline=====$/,/^=====END-SHOT map-baseline=====$/p' \
      | grep -v '^=====' | base64 -d > map-baseline.jpg

## Which Xcode

The `macos-26` image and Xcode 26.6, the version the app's own documents name. It matters: with
Xcode 26.3, the newest on the `macos-15` image, the same commit does not compile (the type checker
gives up on one expression in `FAAChartCompiler.swift`, and `cos` is ambiguous in
`AirportSymbolRenderer.swift`). Those are differences between compilers, not errors this job is
meant to find, so the Xcode is pinned in the workflow's `env:` block.

## What to change

| To | Edit |
|---|---|
| run other unit tests | `only-testing.txt` |
| take other screenshots (other launch arguments) | `screenshots.txt` |
| use another Xcode, simulator, or MapLibre release | the `env:` block of the workflow |
| say what the checked branch is stacked on | `BASE_COMMIT` in the same block |

## What a green run does not tell you

- Nothing about the fork's behaviour: the map engine here is upstream's.
- Nothing about the local language-model path: llama is absent, so everything behind
  `canImport(llama)` is not compiled.
- Only the simulator slice for one architecture is built, in the Debug configuration.
- Package versions are resolved fresh each run (the generated project has no `Package.resolved` in
  git), so a new release of a dependency can change the result. The job prints what it resolved.
