# CI for a scratch branch

The iOS app does not build from a clean clone: it links two frameworks that are built locally and
git-ignored (`ios/Vendor/MapLibre.xcframework`, a fork of MapLibre Native, and
`ios/Vendor/llama.xcframework`). `.github/workflows/flight3d-ci.yml` builds it anyway on a macOS
runner, with stand-ins, to answer one question about a commit: **does it compile?** Then two smaller
ones: do a few unit tests pass, and what does the screen show. And one more when asked: do a chosen
few UI tests pass in the simulator.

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
     `shims/uitests/*.swift` are copied into the UI tests, and only when UI tests are to be run.
   - **Two schemes of its own**. `CIUnitTests`: the app and its unit tests, without the UI tests, so
     that a UI test that does not compile cannot keep the unit tests from running. `CIUITests`: the
     app and its UI tests, without the unit tests, for step 7.
   - No source file of the app or its tests is edited; `ios/project.yml` is, as said above, and
     only in the job's own checkout. When UI tests are to be run, the files `ui-exclude.txt` names
     are deleted there too (see "UI tests" below). The job prints `git status` after this step to
     show all of it.
3. Builds the app for the simulator (`scripts/xcb.sh`). Swift and Metal sources alike.
4. Installs the app in the simulator, starts it once for every line of `screenshots.txt`, and prints
   the screen (`scripts/screenshots.sh`).
5. Compiles every unit test, then runs the ones listed in `only-testing.txt` plus
   `CIMetalProbeTests`, which says what Metal the simulator has (`scripts/run_tests.sh`).
6. Compiles the UI tests.
7. Runs the UI tests listed in `ui-only-testing.txt`, if any (`scripts/run_ui_tests.sh`). The list is
   empty unless someone fills it, and then this step is skipped.

The job is red when step 3 or 5 fails. Steps 4, 6 and 7 are reported in the `@@VERDICT` line and do
not change the colour.

Files under `ios/` that differ from the workflow's `BASE_COMMIT` count as *changed*: an error in one
is marked `(changed)`, and warnings are printed for those files only.

## Reading a run

The job uploads no artifacts and uses no caches. Everything it has to say is in the log:

- lines that start with `@@` — `@@ENV`, `@@PREP`, `@@APP` (the app), `@@TESTS` (compiling the unit
  tests), `@@RUN` (running them), `@@METAL`, `@@SHOT`, `@@CRASH`, `@@UITESTS` (compiling the UI
  tests), `@@UIRUN` (running them), `@@VERDICT`.
  Compiler errors are `@@APP error: path:line:col: error: message`, paths relative to the repository.
- screenshots, as JPEG in base64 between `=====BEGIN-SHOT <name>=====` and `=====END-SHOT <name>=====`.

`python3 ci/results.py [run-id] [folder]` waits for the run, prints the `@@` lines and writes the
screenshots to files. With no run-id (or `""`) it takes the run of the commit checked out where it is
started, so that a run which has not appeared yet is not mistaken for the one before it. It waits
nine minutes at most (`CI_WAIT_MINUTES`) and exits with 3 if the run is still going: start it again.
By hand:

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

## Checking a state of a branch

The branch to check never has to be pushed; the job sees it only through this scratch branch. In
the worktree that has the scratch branch checked out (`<branch>` is the branch to check):

    git merge --no-ff -m "Merge <branch> for a CI run" <branch>
    git push origin claude/flight-3d-ci
    python3 ci/results.py            # waits for the run, prints the @@ lines, writes the screenshots

If the merge conflicts, or `<branch>` was rewritten (rebased, amended), do not resolve anything by
hand: start again from the branch itself and put the CI files back on top. The scratch branch may be
force-pushed, and this way its `ios/` is exactly the branch's.

    git merge --abort                       # if a merge is under way
    ci=$(git rev-parse HEAD)                # the scratch tip: it has the CI files
    git checkout -B claude/flight-3d-ci <branch>
    git checkout "$ci" -- .github/workflows/flight3d-ci.yml ci
    git commit -m "CI files on top of <branch>"
    git push --force origin claude/flight-3d-ci

(`--force-with-lease` needs a remote-tracking ref for the scratch branch, which a clone that fetches
only its main branch does not keep; name the branch in the push, as above, and nothing else moves.)

Every push to the scratch branch starts a run and cancels the one before it if that is still going.
A run takes about 20 minutes when everything builds, and about 7 when the app does not compile. UI
tests, when any are listed, add a minute for building them, a minute and a half around the run of
them, and their own time: the ones run so far took between 25 seconds and two minutes each.

## UI tests

`ui-only-testing.txt` names the UI tests to run, one `ATCTranscribeUITests/<Class>` or
`ATCTranscribeUITests/<Class>/<testMethod>` per line. While it has no line, nothing in this section
happens: the UI tests are compiled as they are in the commit and the verdict says
`ui-tests-run=not-run`.

With a line in it:

- The files named in `ui-exclude.txt` are deleted from the job's checkout before the project is
  generated (`@@PREP ui-exclude:` says which). One file that does not compile would otherwise keep
  every UI test from running, and one such file is there at the base commit. So `ui-tests-build`
  then speaks of the UI tests without those files.
- The rest is built through the scheme `CIUITests` and the listed tests are run with
  `test-without-building`, one at a time, on the simulator the job chose. XCTest runs them in the
  order of their class names, not in the order of the list.
- Before them the job starts the app once itself and answers the system's location question (see
  "Location" below). `@@UIRUN first launch:` says how that went. It is not one of the tests and
  is not counted with them.
- Every test method gets a line, and a test that failed or was skipped is followed by what XCTest
  said about it, with the file and line:

      @@UIRUN test: passed MapControlsUITests/testZoomAndCenterControls seconds=29.465
      @@UIRUN test: failed SomeUITests/testSomething seconds=48.120
      @@UIRUN failure: testSomething: ios/ATCTranscribeUITests/SomeUITests.swift:105: XCTAssertTrue failed - …
      @@UIRUN test: failed SomeUITests/testThatTakesTooLong seconds=309.850
      @@UIRUN failure: testThatTakesTooLong: stopped by XCTest: it exceeded its execution time allowance of 5 minutes …
      @@UIRUN test: skipped ConsoleUITests/test5_proofOfLifeButton seconds=1.604
      @@UIRUN skip: test5_proofOfLifeButton: ios/ATCTranscribeUITests/ConsoleUITests.swift:234: Test skipped - …
      @@UIRUN tests: total=4 passed=1 failed=2 skipped=1 unfinished=0 seconds=389.039
      @@UIRUN location question: the listed tests looked for it 1 times and had to answer it 0 times
      @@UIRUN result: ** TEST EXECUTE FAILED ** exit=65 errors=0 warnings=0 seconds=462

  At most four messages are printed for one test, each cut to a few lines. `unfinished` is a test
  that started and never reported (the run was stopped, or the test runner died). The last lines
  each failed test wrote (XCTest's own account of its steps) follow in the log, unmarked.
- `@@UIRUN missing:` is a line of the list that ran no test: misspelt, not a UI test, or in a file
  that `ui-exclude.txt` leaves out. It counts as a failure of the step.
- For the first test that fails, the simulator's screen is printed as the screenshot
  `ui-after-failure`, and its `@@SHOT` line names the test. The picture is taken while the tests
  run, within a second or so of the test saying that it failed, not after the run: by then the
  next test has started the app afresh, and once all are done the app is gone and the screen is
  the home screen. (`UI_FAILURE_SHOTS` in the workflow is how many failed tests get a picture;
  the second is `ui-after-failure-2`.) The pictures a test attaches itself stay in the result
  bundle on the runner and are lost with it: nothing can be uploaded. If the app crashed and left
  a report, `@@CRASH name=ui-tests` lines give the exception and the top of the crashed thread.
- `ui-tests-run` in the `@@VERDICT` line is `success`, `failure`, `skipped` (tests were listed, but
  the UI tests did not build) or `not-run` (none were listed). A failure here does not turn the job
  red. The job is red for the app and the unit tests only.

What a UI test finds when it starts: an iPad in portrait (a test can turn it with
`XCUIDevice.shared.orientation` and should turn it back); the app installed, and started once
before (below); whatever earlier launches in the same run saved, since the app is not reinstalled
between tests; and the network, as for the screenshots. Launch arguments are the test's own
(`XCUIApplication().launchArguments`), each element handed to the app as one argument whatever it
contains.

Location. The app asks for the device's location as it starts, and the system's question lies over
the middle of the screen until it is answered. Granting location from outside, as the screenshots
step does, did not last for the UI tests: xcodebuild installs the app again before them, and the
question was there for the first test that started the app, whether location had been granted
before the run or was granted again and again while xcodebuild got ready. So the job runs a test
of its own first, `AAFirstLaunchUITests` from `shims/uitests/`: it starts the app with
`-atc.onboardingDismissed YES`, taps "Allow While Using App" if the question is there, and ends
the app. The answer holds for the rest of the run. Whether it did is in the log and need not be
taken on trust: `@@UIRUN first launch:` says whether the question came up then, and
`@@UIRUN location question:` counts how often a listed test looked for the question's button (many
of the tests do, when the app has started) and names the tests that had to tap it.
`@@UIRUN … location record:` lines show what the simulator had on record before and after. A test
that must itself be the first start of the app after an install needs `UI_FIRST_LAUNCH: "0"` in the
workflow, and must then answer the question itself.

Limits, all in the workflow: `UI_TEST_ALLOWANCE_S` (one test; XCTest stops it there and counts it
as failed, and the tests after it still run), `UI_RUN_LIMIT_S` (all of them; the step stops
xcodebuild there and still reports), and the `timeout-minutes` of the step and of the job above
those.

To try a change to this job without waiting for all of it, add a file `ci/fast.txt` (its content
does not matter): the screenshots and the unit tests are then left out. Such a run is never green.
Delete the file again.

## What to change

| To | Edit |
|---|---|
| run other unit tests | `only-testing.txt` |
| run UI tests in the simulator | `ui-only-testing.txt` |
| leave a file of the UI tests out when they are run | `ui-exclude.txt` |
| give a UI test, or all of them, more time | `UI_TEST_ALLOWANCE_S`, `UI_RUN_LIMIT_S` and the timeouts in the workflow |
| see the screen of more than the first UI test that fails | `UI_FAILURE_SHOTS` in the workflow |
| have a listed UI test be the first start of the app | `UI_FIRST_LAUNCH: "0"` in the workflow |
| leave the screenshots and unit tests out for a quick run | a file `ci/fast.txt`, while it exists |
| take other screenshots (other launch arguments) | `screenshots.txt` |
| see part of a screen at full resolution | a fourth field, `crop X Y WIDTH HEIGHT`, on its line of `screenshots.txt` |
| make every screenshot larger or smaller | `SHOT_MAX_PX` and `SHOT_JPEG_QUALITY` in the workflow's `env:` block |
| add a declaration the stand-in MapLibre lacks | a Swift file in `shims/app/` |
| use another Xcode, simulator, or MapLibre release | the `env:` block of the workflow |
| say what the checked branch is stacked on | `BASE_COMMIT` in the same block |

## What a green run does not tell you

- Nothing about the fork's behaviour: the map engine here is upstream's.
- Nothing about the local language-model path: llama is absent, so everything behind
  `canImport(llama)` is not compiled.
- Only the simulator slice for one architecture is built, in the Debug configuration. Code inside
  `#if !DEBUG` or `#if !targetEnvironment(simulator)` is not compiled, and nothing is archived.
- The simulator's Metal device is not a device's: it reports GPU families apple1 and apple2 only,
  and it draws through the runner's virtual GPU. A picture from it shows that a view draws, not
  how fast, and not what a newer GPU family would allow.
- The UI tests are compiled, and run only when `ui-only-testing.txt` lists some; a UI test that
  fails leaves the run green. At the base commit one of their files does not type-check with this
  Xcode (`NewFeaturesLiveUITests.swift:484`), so compiling them fails before any branch is merged,
  unless UI tests are being run and `ui-exclude.txt` leaves that file out; look for errors in other
  files.
- A UI test that passes here passed against the stand-in map engine, on a slow machine, with the
  network of the day. One that fails may be failing for any of those reasons.
- Screenshots are of an iPad in portrait, after a fixed wait, with whatever the network gave the
  app in that time (charts, winds).
- Package versions are resolved fresh each run (the generated project has no `Package.resolved` in
  git), so a new release of a dependency can change the result. The job prints what it resolved.
