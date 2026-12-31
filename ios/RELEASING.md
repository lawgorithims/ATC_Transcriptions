# Pre-submission checklist

What has to be true before a build goes to TestFlight or the App Store. `RECOVERY.md` covers how to
ship from a bare machine; this covers what to ship.

## 1. Refresh the bundled nav data — at SUBMISSION, not every cycle

**The rule: refresh the bundle when you submit a build, and at no other time.**

This used to be a 28-day chore, and it was skipped: on 2026-10-20 the bundled `cifp.sqlite` was cycle
2607 and `apt.sqlite` was 2026-07-09, both **76 days past expiry**, and a clean install opened on a
red "2 datasets have expired" banner. It is no longer a chore, because `NavDataLibrary` now updates
procedures, airports and the plate index over the air. The bundle is only the **floor** — what a
first launch with no signal has to work from — so it needs to be current when it ships and nothing
more.

Each refresh also costs ~30 MB of git history permanently. Doing it per cycle instead of per release
buys nothing a download does not already cover, and the repository pays for it forever.

```bash
# the cycle IN FORCE today, not the next one — see §2
python3 ios/Tools/build_cifp.py       --date <YYMMDD>     --out ios/ATCTranscribe/Resources/nav/cifp.sqlite
python3 ios/Tools/build_apt.py        --date <YYYY-MM-DD> --out ios/ATCTranscribe/Resources/nav/apt.sqlite
python3 ios/Tools/build_procedures.py                     --out ios/ATCTranscribe/Resources/nav/procedures.json
```

Three more things in the bundle age and are rebuilt for a submission: the overview charts drawn where no
chart pack is loaded, the airspace, and the GPS almanac.

```bash
python3 charts/build_overview_bases.py --cycle <MM-DD-YYYY> --packs <packs dir> \
        --clips <aviationCharts clone>/clippingShapes --work <scratch>/overview \
        --out ios/ATCTranscribe/Resources/basemap
python3 ios/Tools/build_airspace_db.py --nasr-zip <NASR subscription zip> --date <YYYY-MM-DD> \
        --out ios/ATCTranscribe/Resources/nav/airspace.json          # Class B, C and D
python3 ios/Tools/build_sua.py --out ios/ATCTranscribe/Resources/nav/airspace.json   # then special use, merged in
bash ios/Tools/fetch_gps_almanac.sh
```

`plate_georef.json` rolls **with** `procedures.json`, never on its own. It stores a page→ground
transform per plate PDF, and the app fetches that PDF from the cycle `procedures.json` names — so if
the two disagree, the overlay gets a transform for geometry the pilot is not looking at. Measured on
the 2607→2610 roll: of 9,007 plates in both, 24 had a transform that moved — 22 by more than 500 m,
14 by more than 2 km, the worst (`00095VA.PDF`) by 17.6 km on a ~68 km-wide page. Every one of those
24 rows stays comfortably inside `isPlausible`, so nothing at runtime can catch it: a stale table
misplaces silently rather than gapping. Needs PyMuPDF + numpy (no system python here has `fitz` — there is a venv at
`~/CommSight/plate-georef-venv`), ~2.6 GB of plate PDFs and about 10 minutes at 16 workers:

The table has **two halves and they are built by two different tools**, in this order:

```bash
CACHE=<scratch>/plates_cache_<cycle>            # one dir PER CYCLE — contents differ, filenames don't
python3 ios/Tools/fetch_plates.py --cycle <cycle> --cache "$CACHE"   # re-run until it exits 0

# 1. approach charts — the FAA's own embedded transform
~/CommSight/plate-georef-venv/bin/python3 ios/Tools/build_plate_georef_embedded.py \
        --cache "$CACHE" --iap-only --out <scratch>/iap_georef.json

# 2. airport diagrams — fitted, then MERGED into the same file
~/CommSight/plate-georef-venv/bin/python3 ios/Tools/build_apd_georef.py \
        --cache "$CACHE" --merge-into <scratch>/iap_georef.json \
        --out ios/ATCTranscribe/Resources/nav/plate_georef.json
```

Each builder counts an uncached plate as a silent skip, so a half-finished download yields a valid,
correctly-shaped, half-empty table. `PlateGeorefTests` holds the floors (>85% of each index, cycles
equal, no orphan rows).

**The approach half** is the FAA's own page→ground transform, read out of the geospatial PDF — exact,
nothing inferred. Cycle 2611 covers 9,898 of 11,162 IAPs (88.7%). The missing ~11% carry no `/VP`
viewport at all (the FAA does not publish them as geospatial PDFs — mostly military and high-altitude
charts) and correctly fall back to hand-align.

**The airport-diagram half is FITTED**, because the FAA publishes no embedded transform for airport
diagrams whatsoever — probed across 2611, an APD has no `/VP`, `/Measure`, `/GPTS`, `/LPTS` or `/GCS`.
So every diagram used to be a georeference miss, which is what hid the ownship dot, the ADS-B traffic
and "Overlay on map" on the one chart a pilot reads while the aircraft is moving on the ground.
`build_apd_georef.py` instead matches the runway strips the chart DRAWS to the surveyed runway ends in
`apt.sqlite`: two matched endpoints fix a similarity exactly, and every other runway on the field then
scores it without having contributed to it. Cycle 2611: **890 of 925 diagrams (96.2%)**, out-of-sample
residual median 2.9 m / p90 6.7 m / max 17.5 m, and 881 of 891 rotations landing within 1° of a right
angle — which is what a cartographic product does and a lucky fit does not. A single-runway diagram
consumes both control points in the fit, so its residual is 0.0 by construction and proves nothing;
those are gated instead on the drawn runway WIDTH, which the fit never looks at. 227 of the published
rows rest on that check alone.

⚠️ **`rotationDeg` is CLOCKWISE-from-north** (`PlateSimilarity.Placement`'s convention), so both
builders negate the counter-clockwise angle they fit. `build_plate_georef_embedded.py` did NOT, from
its first commit, and nothing noticed for cycles: approach plan views are north-up and the largest
rotation in the whole table is 1.41°, so the error was twice a number that is nearly zero. Checked
against the FAA's own embedded control points on `05932IL31.PDF` (KFFC, rotation 1.33°), the old
entry misplaced them by 14.09 page points and the corrected one by 1.35. It had to be found before
diagrams could ship at all: a diagram is routinely turned a quarter turn to fit a long runway onto a
portrait page, and a ±90° page read as ∓90° misplaces ownship by kilometres.

Then confirm the counts did not collapse. A builder that fetches a bad source and writes a valid,
nearly-empty database is the failure mode that has actually happened here (`build_sua.py`, 2026-10-19,
2,829 → 1,286 features), so compare against the outgoing file before you commit:

```bash
sqlite3 <new>.sqlite "select count(*) from airport;"   # vs the same query on the old one
```

`BundledNavDataTests` enforces the rest — dateable provenance, nothing effective in the future,
nothing more than one extra cycle stale, and the same corpus checks a download must pass.

### The GPS almanac, every build

```bash
bash ios/Tools/fetch_gps_almanac.sh       # newest almanac -> Resources/gps/almanac.yuma.txt, then commit it
```

The app stops trusting the almanac 90 days after its date, and from then on it cannot tell jamming from an
ordinary loss of signal: real jamming shows only as "GPS position unusable". Nothing downloads a newer one, so
a build is good for 90 days less the almanac's age when it shipped. One went stale this way on 2026-10-24 and
nobody noticed. `BundledAlmanacTests` fails when the bundled file is more than 30 days old. It fails on an old
checkout too, and the answer there is the same: run the script.

## 2. Bundle the cycle IN FORCE, never the next one

The FAA posts each cycle weeks early, so "grab the newest file on the server" is the natural mistake
and it is the dangerous one.

`NavDataUpdate.activeURL` re-checks `isNotYetEffective` on an **installed** (downloaded) database, so
a download cannot go live early. It then falls through to the bundle **unconditionally** — the bundle
is never date-checked, because it was never supposed to be ahead of anything. A bundled future cycle
is therefore served as current: no banner, no refusal, nothing on screen to notice. That is worse
than shipping stale data, which at least announces itself.

Next cycle belongs in the staging pipeline instead (§5), where devices pre-download it and it
activates by itself at 0901Z on its effective date.

## 3. Checks that must pass

```bash
cd ios
~/.xcodegen/xcodegen/bin/xcodegen generate
xcodebuild -project ATCTranscribe.xcodeproj -scheme ATCTranscribe \
  -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' -configuration Debug build-for-testing
xcodebuild ... test-without-building -only-testing:ATCTranscribeTests     # unit
xcodebuild ... test-without-building -only-testing:ATCTranscribeUITests   # UI
# and a RELEASE build, which the simulator loop never exercises:
xcodebuild -project ATCTranscribe.xcodeproj -scheme ATCTranscribe \
  -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

UI-suite skips are expected and should be *read*, not counted: transcription tests skip in an
EFB-only build (correct), landability tests skip without an `.lzpack` in the simulator, and the
screenshot job is opt-in. A skip proves nothing — if a skip count changes, find out why.

Build the simulator gate **signed**, as above, with no `CODE_SIGNING_ALLOWED=NO`. An unsigned
simulator build has no keychain access group, so nothing can be stored in the Keychain: five unit
tests skip, saying so, and the unit skip count goes up by five. They are the two Keychain tests in
`InstallIdentityTests`, `AuditStorageTests.testALateRefreshDoesNotSignThePilotBackIn` and
`testALateRefusalOfAnOldSessionKeepsTheNewOne`, and
`AccountSignOutTests.testARefusedSignOutKeepsTheCredential`. On a signed build none of the five
skips. Only the Release build above is unsigned.

⚠️ **Run the unit suite on a simulator, never on a physical device.** The unit tests are hosted in
the app, so on a device they work on that device's real stores. Several account test classes clear
the stored session and the record that the device has registered an account, which leaves a
pilot's own iPad signed out and opening on the sign-in screen at its next launch
(`HANDOFF_ACCOUNT_REQUIRED.md` §4).

### The account sign-in screen, by hand, on a signed device

An Obelisk account is required, and the screen that asks for it is the first thing a new pilot and
an App Store reviewer see. **No automated run meets the real one.** The UI tests put it up with
`--account-gate closed`, which is `#if DEBUG`; a Release build is only compiled here, never
launched; and an unsigned build never shows it by itself, because its Keychain answers `-34018`
and the app reads "the Keychain did not answer" as a reason to open. So before every submission,
walk it once on a real device with the signed build. The full script and the device matrix are in
`HANDOFF_ACCOUNT_REQUIRED.md` §5 and §6; this is the short form.

⚠️ **Do this on a device that Obelisk has not seen moving in the last hour.** The app notes, on
every device, when it sees 5 knots or more or a flight being recorded, and it keeps that note for
an hour. Inside that hour the sign-in screen offers Continue at once, and inside an hour of
30 knots it is not shown at all. So after a drive to the airfield with Obelisk open, steps 1, 2,
3 and 5 will look like failures when the app is doing what it was built to do. Use a device that
has been still for over an hour and is not recording a flight, or delete the app and install it
again, which clears the note.

0. **The server first, before the device:**
   ```bash
   curl -sI https://obeliskaerospace.com/api/version
   ```
   It must be a `200` with no redirect to another host, and a GET must return the version JSON the
   app already reads (`AppUpdateRule.Site`). ⚠️ **If it is anything else, every device reads "no
   connection", offers Continue at once, and nobody ever meets the requirement.** Nothing on screen
   says so, and no pilot is locked out, which is why this can only be caught here.
1. **A device that has never signed in shows the sign-in screen at launch.** Deleting the app from
   a device that HAS signed in is not expected to make it one: the registration record is kept in
   the Keychain as well, and Keychain items normally outlive a reinstall. Use a device that has
   never held an account, or sign out in the app and relaunch.
2. **Outdoors, standing still, with a connection:** under the form the screen says "Checking the
   connection and GPS…", and then "This device has a connection and is not moving. Sign in or
   create an account to continue." "Continue without signing in" does not appear.
3. **In airplane mode, relaunch:** "Continue without signing in" appears, over the line "Obelisk
   cannot reach the account server from here. Obelisk will ask again the next time it opens." Tap
   it; the map is usable. Relaunch; it asks again.
4. **Airplane mode off. Create an account on the screen, or switch the form to Sign in and use an
   existing one** (a device that has never signed in opens on Create account). **Relaunch: no
   sign-in screen.** Relaunch in airplane mode: still none.
5. **Sign out, standing still, while the device is still signed in.** The app keeps running.
   Relaunch: the sign-in screen is back. Sign in again, so that the next step has a session to end.
6. **End the session from the server side** (or wait it out) and relaunch on the ground with a
   connection: still no sign-in screen. Settings says "Signed out · sign in again", and that is
   all.
7. **Sign in with the App Review demo account** on this build, at Settings → Account, which shows
   the sign-in form because step 6 left the device signed out. Check the account still exists; a
   reviewer may have deleted it. It is in App Store Connect and nowhere in this repository.

**If step 6 shows the sign-in screen, stop.** That is a registered pilot behind a wall, the one
thing the design exists to prevent, and it does not ship.

**If step 2 shows Continue, read the line under the button before deciding anything.** The second
sentence is always "Obelisk will ask again the next time it opens." The first says why:

- **"The aircraft is in use, so signing in can wait."** Obelisk saw this device moving, or
  recording a flight, in the last hour: close the app and wait an hour, or delete and reinstall.
  Or a recording that was cut off, or an engine-out engagement, is still on the books: continue,
  save or discard the recording or end the engagement, and relaunch.
- **"Obelisk cannot reach the account server from here."** The server check failed: go back to
  step 0.
- **"Obelisk cannot confirm that the aircraft is parked."** The GPS did not settle in time, which
  happens: the screen waits about twenty seconds for a position good enough to prove it, and a
  button once offered is never taken away. Relaunch and try again.
- **"Signing in did not go through."** A sign-in attempt in this launch failed without the
  server's own answer, or three attempts were refused. Relaunch.

None of those is a lockout, and none blocks a release by itself. But if step 2 never holds on any
device outdoors, the requirement is not being enforced in practice. The timings are
`AccountGate.ExitWatch.Config`, and the device matrix in the handoff is where to write down what
each device did.

## 4. Build number

`BUILD_NUMBER` must be the next unused integer; App Store Connect rejects one it has seen before.
Ask App Store Connect for the latest, not the local `build/` directory.

`MARKETING_VERSION` (in `project.yml`) must be higher than the last version **approved** for the
App Store. Once a version is approved, its TestFlight train closes and every further upload on it is
refused at export (errors 90062 and 90186). 1.0 went live, so builds now ship as 1.0.1 (N); bump it
again after each App Store release.

## 5. Cycle rolls are NOT app releases

Charts and nav data roll on their own clocks and do not need a build. Nothing in this section writes to
`ios/ATCTranscribe/Resources`: the bundle changes only for a submission (§1).

Charts have a 56-day cycle, nav data a 28-day one. The FAA posts both weeks early, so build and stage as
soon as a cycle appears. Staging is what makes the roll invisible to pilots who have the app open.

### Charts

⚠️ **Give each cycle folders of its own.** Every "is it built already" check is "does the file exist", and
the FAA's file names carry no cycle. In a shared folder last cycle's charts are used again.
`publish_packs.py` refuses the result, hours later.

```bash
export CYCLE=<MM-DD-YYYY>
export OUT=<scratch>/$CYCLE/packs WORK=<scratch>/$CYCLE/work WARPDIR=<scratch>/$CYCLE/warp
UPLOAD=0 ./charts/build_all_packs.sh                 # sectionals and IFR low
UPLOAD=0 ./charts/build_ifr_high_conus.sh            # IFR high; without it the publish is refused

# ahead of the date: rehearse, then stage
~/chartenv/bin/python3 charts/publish_packs.py --stage-next --dry-run
~/chartenv/bin/python3 charts/publish_packs.py --stage-next

# from 09:01Z on the effective date (it refuses earlier): nothing is uploaded again
~/chartenv/bin/python3 charts/publish_packs.py --promote
```

If the cycle is already in force, use `--publish` in place of `--stage-next`, and there is nothing to promote.

### Nav data

All three files, always together, in a folder outside the app. The plate index names the cycle every plate
is fetched from, so one left behind takes the plates away. `build_procedures.py` reads the cycle in force
unless it is given the address of another one.

```bash
DIR=<scratch>/nav-<YYNN>
mkdir -p "$DIR"
python3 ios/Tools/build_cifp.py       --date <YYMMDD>     --out "$DIR/cifp.sqlite"
python3 ios/Tools/build_apt.py        --date <YYYY-MM-DD> --out "$DIR/apt.sqlite"
python3 ios/Tools/build_procedures.py --metafile https://aeronav.faa.gov/d-tpp/<YYNN>/xml_data/d-TPP_Metafile.xml \
        --out "$DIR/procedures.json"

# ahead of the date: rehearse, then stage
~/chartenv/bin/python3 nav/publish_nav.py --stage-next --dry-run --from-dir "$DIR"
~/chartenv/bin/python3 nav/publish_nav.py --stage-next --from-dir "$DIR"

# from the effective date
~/chartenv/bin/python3 nav/publish_nav.py --publish --from-dir "$DIR"
```

Without `--from-dir`, `publish_nav.py` publishes what is in the app bundle.

### Correcting data that is already out

Rebuild what was wrong into the same folder and run `--publish` again (`--stage-next` for a staged cycle).
Leave the good chart packs where they are: the index must still list all of them. The index then carries a
new hash for the corrected file, and devices that have the old one offer or fetch the new one. The old one
stays in use until the new one is on the device. Only app versions that read the hash do this.

Both publishers share one flag shape: the ACTION (`--publish` / `--stage-next`, plus `--promote` for
charts) is exclusive, and `--dry-run` modifies whichever you pick, so every mode can be rehearsed.

## 6. What only a release can deliver

Anything in the **app binary**: `NavDataLibrary` itself, the download policy, the pre-cache, the
Features gate. Devices on an older build get none of it no matter what is published, because the
code that reads the manifest is the thing being shipped.
