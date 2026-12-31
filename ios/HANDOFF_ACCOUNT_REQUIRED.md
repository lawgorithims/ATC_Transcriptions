# Obelisk — Handoff: an Obelisk account is required

> For the next session, running **locally on the Mac**. Written 2026-12-31 by a cloud session with no
> Swift toolchain and no route to a Mac, so **none of this change has been compiled or run.** The
> change was then reviewed the same day, in six passes with a second reader checking each finding.
> The fixes to the app and to these documents are in; what was found and left is listed in §4
> (tests not written) and §7. That review could not compile anything either. Pairs
> with `RELEASING.md` (the gate and the ship), `APP_STORE_LISTING.md` §2 and §5 (what Apple is told)
> and `HANDOFF_MONETIZATION.md` §7 (the invariants this had to stay inside).

> ⚠️ **This repo is PUBLIC.** No price, no credential, no demo account, no App Store Connect key id
> and no build-box host is in this file, and none may be added to it. The App Review demo account
> is created by the owner on the live site and typed into App Store Connect. It is never committed.

---

## 0. The one thing to know

**An Obelisk account is now required, and the code that requires it has never met a compiler.**
Getting it to build and the suites green is the first job. Walking it by hand on a signed device
is the second, and it is not optional: no automated run meets the real sign-in screen (§4).

- Branch: **`claude/great-shannon-z0guvn`**, based on `origin/main` at `2f0eef3`.
- **No What's New entry was added and `MARKETING_VERSION` was not changed.** Both wait for a build
  number that has to be read from App Store Connect. The prepared text is in §8.
- **Nothing is sold and nothing is locked.** `EntitlementStore` and `Entitlements` were not
  touched. `EntitlementStore.resolve()` still grants everything and still does not read the
  account.
- **Three things are left for the owner that no code here does** (§8.5): update the Location
  purpose string, re-read the website's privacy policy and landing copy, and read the live App
  Review guidelines.

The owner's decisions, which this change implements and does not reopen:

1. An account is mandatory from this build. There is no compile flag.
2. Once a device has registered, nothing the network says may put a wall in front of the pilot
   again. In flight, or with no connection, the pilot can always get to the app.
3. Existing pilots are treated like new installs. There is no grandfathered cohort.
4. The only reason given for the account is that the pilot's plan is held on it.
5. The pilot's own Sign out or Delete account brings the sign-in screen back at the next launch,
   never in the middle of a session.

---

## 1. What the app does now

Be exact about this when writing anything a pilot or a reviewer will read. Two things are easy to
overstate: what happens with no connection, and how firmly the screen holds on the ground.

### At launch

| The device | What happens at launch |
|---|---|
| **Has registered an account** | No sign-in screen. Not with no connection, not after the session has ended on the server, not if the server is down. If the session ended, Settings says "Signed out · sign in again" and nothing else changes. |
| **Has not registered** (a fresh install, or an existing pilot who never made an account) | The sign-in screen is over the app at the first frame. See below for when it can be passed. |
| **The pilot signed out or deleted the account** | The app keeps running for that session. The sign-in screen is back at the next launch. |
| **Cannot tell** (the Keychain did not answer, about the registration record or about the session token, or a store holds something this code never wrote) | No sign-in screen. Unknown is never read as "not registered". |
| **Was seen at 30 knots or more in the last hour** | No sign-in screen at all on that launch, registered or not. A relaunch in the air must not start with a question. |

"Seen" means a speed measured with a live GPS fix while Obelisk was on screen. The app notes it
every fifteen seconds and whenever it goes to or from the background, on every device, registered
or not, because the launch that needs the answer is the next one. A speed remembered from before
a stop is not noted again as if it were new.

### When the sign-in screen offers "Continue without signing in"

On a device that has not registered, the button is offered **at once** when any of these is true:

- **the aircraft is moving**: 5 knots or more as far as the app knows, or a flight is being
  recorded. "As far as the app knows" means the last speed GPS gave stands until a newer one
  replaces it;
- **a flight is on the books**: a recording that was cut off and is waiting to be saved, or an
  engine-out engagement. Both survive a restart, which is the point;
- **Obelisk saw this device moving in the last hour**, as of the moment the screen appeared: 5
  knots or more, or a recording running, noted the same way as the 30-knot case above. This is
  what covers a relaunch on the taxiway, in the run-up or in a hover, where the aircraft is in
  use and yet standing still with a connection;
- **the account server did not answer** a real request;
- **a sign-in attempt ended without the server's own answer**: no connection, a server error, a
  rate limit, a page that was not ours;
- **three sign-in attempts in one launch were refused**, whatever the refusals said, a wrong
  password included. The server check proves that one public route works and says nothing about
  the sign-in routes, so a server that only ever refuses must not be able to hold the screen up.

And **after a wait** when none of those is true:

- **about twenty seconds** in which the app could not prove both that the server is answering and
  that the device is standing still;
- **forty-five seconds** of unbroken checking, which is the limit while iOS has its Location
  question on screen (the twenty seconds do not run while that question is up). A real trip to
  the background starts both counts again.

At 30 knots or more the screen takes itself away without being asked. A pilot who continues is
asked again the next time the app opens. A button once offered is never taken away again in that
launch.

⚠️ **With no connection the app does not "open without asking".** The sign-in screen appears, and
the pilot taps Continue. Do not write the first when you mean the second. Two launches skip the
screen entirely on a device that has not registered: one within an hour of 30 knots, and one where
the app cannot tell whether the device has registered (the "Cannot tell" row above). No connection
is not one of them.

### When it withholds the button

**Only while it holds both proofs at once, and only when nothing above says the aircraft is in
use:**

- **The account server answered `GET /api/version`.** An answer is asked for again after sixty
  seconds, and the answer already held stands while that re-ask is out. So in practice the screen
  can go on holding for longer than a minute after the connection has gone: sixty seconds, then
  the time the re-ask takes to fail, which is six seconds of silence and at most thirty in all.
  Call it up to about ninety seconds. It ends by itself.
- **Several fresh, undoubted position fixes have sat in one place**: three fixes over eight
  seconds, each heard in the last ten seconds, under 5 knots, within 100 m of the first. A fix
  that carries a speed counts at 100 m accuracy or better; one with no speed counts only at 30 m
  or better. A position is doubted, and does not count, when the integrity monitor does not trust
  it or when Precise Location is switched off.

Either proof lapsing puts the screen back to "checking". Coming back from the background throws
both away.

### The words on the screen

Under the form, one of three things:

| State | What it says |
|---|---|
| Checking | "Checking the connection and GPS…" |
| Required | "This device has a connection and is not moving. Sign in or create an account to continue." |
| Continue offered | the button "Continue without signing in", and one of the four lines below |

| Why Continue is offered | The line under the button |
|---|---|
| Moving, moved in the last hour, or a flight on the books | "The aircraft is in use, so signing in can wait. Obelisk will ask again the next time it opens." |
| The server did not answer | "Obelisk cannot reach the account server from here. Obelisk will ask again the next time it opens." |
| The wait ran out with the server answering | "Obelisk cannot confirm that the aircraft is parked. Obelisk will ask again the next time it opens." |
| A sign-in went unanswered, or three were refused | "Signing in did not go through. Obelisk will ask again the next time it opens." |

The notice at the top of the form says "Obelisk needs an account. Your plan lives on it. Nothing is
sold in this version, and every feature is unlocked."

### What "registered" means

One local fact, kept in two places (`UserDefaults` and the Keychain), written when a sign-in
succeeds and cleared only by the pilot's own Sign out or Delete account. Either place saying yes
is enough. At every launch it is also back-filled from what the device already shows: a session
token on the device, or a device that has signed in before with no sign-out on record. So a pilot
who signed in on 1.0 or 1.0.1 is not asked again by this build. A Keychain that refuses to say
whether a session token is there opens the app for that launch and writes nothing.

### Sign out and Delete account

**Both are refused while the aircraft is moving.** The buttons are greyed and the page says:
"Sign out and Delete account are not available while the aircraft is moving. If the aircraft is
parked, close and reopen Obelisk." Each one brings the sign-in screen back at the next launch, and
the next launch can be in the air, because iOS routinely ends a backgrounded app at altitude.

The second sentence is there because the first can be wrong. "Moving" keeps the last speed GPS
gave until a newer one replaces it. An aircraft that was moving when GPS went quiet, or an iPad
carried indoors where fixes carry no speed, goes on reading as moving until a fix under 5 knots
arrives or the app is started again. Closing and reopening Obelisk clears it.

Both work standing still, and after either the app keeps running until it is closed. Three
details:

- **Both look at the aircraft again after the server call**, which can take twenty seconds on a
  weak link. If it has started to move in that time, the session still ends (or the account is
  still deleted), but the device stays registered and the next launch does not ask. That one case
  goes against decision 5, silently, in favour of decision 2.
- **A 401 in answer to Delete account is not a deletion.** It says the session is dead, not that
  the account is gone. The app ends the session the way it does for any other 401 (held until
  the aircraft stops, if it is moving), keeps the device registered, says "Sign in again to delete
  your account." and reports the deletion as not done. It used to report it as done.
- **A session the server ended in flight** shows, on the Account page: "This session has ended on
  the server. You'll stay signed in until the aircraft is stopped. After that, sign in again when
  you can. Obelisk keeps working in the meantime."

### What else waits for the sign-in screen

- **What's New and the "Download every US chart?" offer** wait until the sign-in screen has gone.
  In a launch that began behind that screen they also wait until the aircraft is not moving,
  because the screen can go away at 30 knots and neither belongs on the map during a takeoff roll.
  A launch that never showed the sign-in screen is unchanged.
- **The one-time launch warnings** (a record that could not be read, a flight that could not be
  recovered) last seven seconds, so they are said when the sign-in screen goes, not underneath it.
- **The recovered-flight save sheet does not wait.** It may present above the sign-in screen.

---

## 2. What landed

The packages were written in parallel against one contract, so treat this table as the plan and
`git diff --stat origin/main` as the authority.

| File | What it is |
|---|---|
| `Core/Account/RegistrationLatch.swift` (new) | The registration record: two stores, `register()`, `release()`, `read()`. |
| `Core/Account/AccountGate.swift` (new) | The whole policy as pure functions: the launch decision, the flight marker kept across restarts, `ParkedWatch`, `ExitWatch`, which sign-in failures hand over the exit, and the Debug launch arguments. **Read its header first.** |
| `Core/Account/AccountStore.swift` | `gateIsOpen`, `isDeviceRegistered`, `signInWentUnanswered` (which three refusals also set), `askedAtLaunch`, the launch decision at the end of `init`, `continueWithoutSigningIn()`, Sign out / Delete refused while moving, and a 401 on delete that no longer counts as a deletion. |
| `Core/Account/AccountAPI.swift` | `hostAnswers()`, and a narrower rule for which failures count as the server's own answer. |
| `UI/Account/AccountGateView.swift` (new) | `AccountGateLayer` (the overlay on the app root, and the note of when the aircraft was last moving) and `AccountGateView` (the screen and its footer). |
| `App/ATCTranscribeApp.swift` | Applies the overlay to `RootTabView()`. Says the launch warnings when the screen goes. Tells the account store about the real aircraft's motion, not a simulated one. `--maplibre` is Debug-only. |
| `UI/Account/SignInView.swift`, `AccountView.swift`, `UI/SettingsSheet.swift` | The copy: why an account is needed, what Sign out and Delete now do, and the form's text in the palette's colour so the night theme stays red. |
| `UI/ConsoleView.swift`, `UI/FullChartOffer.swift` | What's New and the full-chart offer wait for the sign-in screen to go, and for a stop in a launch that began behind it. |
| `UI/WhatsNew.swift` | The build-113 entry only, reworded as history. No new entry. |
| `ATCTranscribeTests/AccountGateTests.swift`, `RegistrationLatchTests.swift`, `AccountGateStoreTests.swift` (new) | The policy, the latch against a fake Keychain, and the store with an injected latch. |
| `ATCTranscribeTests/AccountSignOutTests.swift`, `AccountOnboardingTests.swift`, `AuditStorageTests.swift`, `Fix121AircraftTests.swift` | Existing suites corrected for the new behaviour: sign-out refused while moving, the latch cleared between tests, and two `AccountAPI.failure` expectations that are now `.badResponse`. |
| `ATCTranscribeUITests/AccountGateUITests.swift` (new) | A handful of launches that meet the screen through the Debug arguments. |
| `ATCTranscribeUITests/EFBOnlyChromeUITests.swift` | Says `--account-gate` out loud on every launch, and gained the fresh-install test that meets the sign-in screen and gets past it. |
| `Tools/preview.sh` | Passes `--account-gate open`. |
| The documents | `APP_STORE_LISTING.md`, `APP_STORE_SUBMISSION.md`, `RELEASING.md`, `HANDOFF_MONETIZATION.md`, `EXPERIMENTAL_DO_NOT_MERGE.md`, two lines of the root `ARCHITECTURE.md`, the privacy manifest's comment, `Tools/build_product_page.py` and the regenerated `docs/appstore/PRODUCT_PAGE.txt`. |

---

## 3. Invariants — do not break these

The first five are the header of `AccountGate.swift`. They are repeated here because each one is
the answer to a way this could have locked a pilot out.

1. **The launch gate reads only the registration record, never the session.** A 401, an aged-out
   session, a dead server or a password changed on the website ends a session. None of them can
   bring the sign-in screen back. `clearLocalCredential()` removes the token and the snapshot and
   must never touch the latch.
2. **Unknown is never negative.** The gate closes only when both stores positively said "not
   registered", and the Keychain did not refuse to say whether a session token is there. This is
   the opposite polarity to `Entitlements` and to `InstallIdentity.paywallFirstBuild`,
   deliberately. Do not "fix" either one to match the other.
3. **Decided once, and it only ever opens.** `gateIsOpen` is assigned false in one place, `init`.
   Nothing in a running session may raise the screen over a map somebody is flying with: not a
   refresh, not a sign-out, not a foreground, not Split View.
4. **A closed gate can always be passed when it cannot fairly be met.** Anything unknown counts as
   flying, or as no connection. A server that only refuses does not hold it either: three refusals
   in a launch offer the exit. `continueWithoutSigningIn()` has no guard inside it, on purpose.
5. **Nothing time-derived closes anything.** The clock appears only in terms that open.
6. **Only the pilot re-arms it, and not in the air.** Sign out and Delete account write `released`
   after the credential is cleared, in that order, so a sign-out that dies half-way fails toward
   "still registered". They write it only if the aircraft is still not moving once the server
   call has returned. No 401 writes it, the one that answers Delete account included.
7. **It is an overlay on the mounted root, never a `fullScreenCover`, never a root swap.** The map,
   the stores and the scene-phase handlers underneath keep running. `HANDOFF_MONETIZATION.md` §7
   records the incident that rule comes from.
8. **The account does not enter the entitlement gate.** "Mandatory" is never implemented as a
   capability that is refused.
9. **Every argument that forces the screen up or down is `#if DEBUG`** and parsed from
   `CommandLine.arguments`, never from the UserDefaults argument domain.
10. **One reason, and only where it is true.** "Your plan lives on it." Nothing is sold in this
    build and every feature is unlocked. Do not add a second reason to the app, the listing or the
    review notes.

---

## 4. Build it and run the tests

New Swift files were added, so the project has to be regenerated first.

```bash
cd ios && ~/.xcodegen/xcodegen/bin/xcodegen generate
```

```bash
cd ios && xcodebuild -project ATCTranscribe.xcodeproj -scheme ATCTranscribe -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' -configuration Debug build-for-testing
```

The account unit suites first, new and changed, because they are fast and they are the policy:

```bash
cd ios && xcodebuild -project ATCTranscribe.xcodeproj -scheme ATCTranscribe -destination 'platform=iOS Simulator,name=iPad Pro 13-inch (M5)' test-without-building -only-testing:ATCTranscribeTests/AccountGateTests -only-testing:ATCTranscribeTests/AccountGateFlightMarkerTests -only-testing:ATCTranscribeTests/AccountGateParkedTests -only-testing:ATCTranscribeTests/AccountGateExitWatchTests -only-testing:ATCTranscribeTests/RegistrationLatchTests -only-testing:ATCTranscribeTests/AccountGateStoreTests -only-testing:ATCTranscribeTests/AccountSignOutTests -only-testing:ATCTranscribeTests/AccountOnboardingTests -only-testing:ATCTranscribeTests/Fix121AircraftTests -only-testing:ATCTranscribeTests/AuditStorageTests
```

Then the two UI test classes this change touched, then everything, as `RELEASING.md` §3 has it:

```bash
cd ios && bash Tools/uitests.sh ATCTranscribeUITests/AccountGateUITests ATCTranscribeUITests/EFBOnlyChromeUITests
```

Things that will look like failures and are not, and some that will look like a pass and are not:

- **"Executed 0 tests" is not green.** `-only-testing:` takes class names, not file names, and
  xcodebuild runs nothing for a name it does not find and exits 0. `AccountGateTests.swift` holds
  four classes (`AccountGateTests`, `AccountGateFlightMarkerTests`, `AccountGateParkedTests`,
  `AccountGateExitWatchTests`), and all four are named above; the other files hold one class each,
  named after the file.
- **Build the simulator gate signed** (`RELEASING.md` §3). On an unsigned build five unit tests
  skip, all saying there is no Keychain on this host: the two in `InstallIdentityTests`,
  `AuditStorageTests.testALateRefreshDoesNotSignThePilotBackIn` and
  `testALateRefusalOfAnOldSessionKeepsTheNewOne`, and
  `AccountSignOutTests.testARefusedSignOutKeepsTheCredential`. On a signed build none of the five
  skips. One more test does not skip but asserts something different on each:
  `AccountGateStoreTests.testWithNoEvidenceHandedInTheDeviceIsRead` expects a closed gate where
  the Keychain answers and an open one where it refuses.
- ⚠️ **Run the unit suite on a simulator, never on a physical device.** The unit tests are hosted
  in the app, so on a device they work on its real stores. Between them `AccountSignOutTests`,
  `AccountOnboardingTests`, `AccountGateStoreTests` and two tests in `AuditStorageTests` clear the
  stored session, the "has signed in before" bit and the registration record, and one of them
  writes a sign-out to the real record on the way. Before this change that cost a sign-out. Now it
  leaves the owner's own iPad opening on the sign-in screen, with no Continue if it is parked with
  a connection. Signing in again puts it right. Nothing in the code stops such a run; the review
  suggested a simulator-only guard on those classes and on `RegistrationLatch.resetDeviceForTests()`,
  and it has not been written.
- **After a signed unit run, that simulator is a fresh device.** For the same reason: the next
  hand launch of a signed Debug build on it opens on the sign-in screen.
- **An unsigned build never shows the sign-in screen by itself.** Its Keychain answers `-34018`
  to everything, the latch reads that as unknown, and unknown opens. That is invariant 2 working. It
  also means `Tools/uitests.sh` and both screenshot jobs, which build with
  `CODE_SIGNING_ALLOWED=NO`, and `Tools/preview.sh`, which launches the unsigned build that
  `Tools/setup.sh --build` makes, cannot meet the real screen. The UI tests put it up with a Debug
  argument instead, and `preview.sh` passes `--account-gate open`; change that to `closed` to
  preview the screen.
- ⚠️ **So the Release path of the gate is exercised by nothing but the manual pass in §5.** The
  Debug arguments do not exist in Release, and Release is only compiled here, never launched.
- **The Release build matters more than usual.** Several pieces of this are `#if DEBUG` with a
  different Release branch (`showMapLibrePrototype`, the launch-argument parsers and every call to
  them), so a green Debug build says nothing about whether Release compiles. Run the Release build
  from `RELEASING.md` §3 before believing anything.
- **The macOS probe (`Tools/probe.sh`) is not a check of this change.** It compiles all of
  `ATCTranscribe/Core` for macOS, and at `origin/main` that already includes
  `Core/WXImageCache.swift` (imports UIKit), `Core/Account/WebOAuthSignIn.swift` (uses
  `UIApplication`) and `Core/AppUpdate.swift` (calls `WhatsNew`, which lives in `UI/` and is not
  among the probe's sources). So expect it to fail before this change and after it. Build it at
  `origin/main` first if in doubt. Only a new error that names `AccountGate.swift` or
  `RegistrationLatch.swift` belongs here.

The Debug launch arguments, for looking at each state by hand in a Debug build:

| Argument | Effect |
|---|---|
| `--account-gate closed` / `open` | Puts the sign-in screen up, or keeps it down, whatever the latch says. |
| `--account-gate-reach yes` / `no` / `hang` | Pins what the server check answers. `hang` never answers. |
| `--account-gate-motion parked` / `moving` / `unknown` | Pins what the position evidence says. |

In a Debug build, a UI-test launch (anything passing `-atc.onboardingDismissed`) and the app
hosting the unit tests are opened without being asked, so that most existing suites did not have
to change. `EFBOnlyChromeUITests` passes no `-atc.onboardingDismissed`, so it now says
`--account-gate` out loud. None of this exists in Release.

### What the tests do not cover

Each of these was found in review and left, because it needs new test code and there was no
compiler to try it against. They are worth an hour on the Mac.

- **The UI tests do not try a touch through the sign-in screen.** While the screen is up the app
  underneath is hidden from accessibility, so the "cannot be reached" assertions end at "the
  control is not in the tree" and never ask about touches. They would stay green if touches got
  through. Touches are stopped by `allowsHitTesting(false)` on the root and by the opaque
  backdrop; §5 step 2 checks it by hand.
- **No test covers the code that turns real GPS state into parked evidence**
  (`AppModel.accountGateFix`, `accountGateSpeedKt`, `accountGateFlightInProgress`, at the bottom
  of `AccountGateView.swift`). `ParkedWatch` is tested only on samples the tests build by hand.
  Dropping the "last known position does not count" guard, or the "remembered speed does not
  count" one, would put the wall up in flight on cockpit Wi-Fi with the whole suite green.
  `AuditPositionTests` already builds an `AppModel` and feeds it fixes, so a test fits there.
- **No test asserts the "session token found" half of the launch back-fill.** Three tests reach
  that branch on a signed build, and none of them reads the result.
- **No test reaches a sign-in where neither store keeps the registration.** The test that names
  the Keychain refusing covers only that half; the other needs a `UserDefaults` that drops writes
  (`RegistrationLatchTests.CountingDefaults` shows the pattern).
- **No test produces a 401 on Delete account.** `AccountAPI` is a concrete struct, so nothing in a
  test can make it answer.
- **No test covers a sign-out that overlaps the start of a taxi.** This one needs no server: give
  the store an `isMovingProvider` that answers false, then true, call `signOut()` with no stored
  session, and assert the latch still reads registered.

---

## 5. The manual pass, on a signed device

Do this with the signed build that is going to be submitted, on a real device. Write down what
each step showed. The steps are in an order that can be followed straight through: each one
leaves the device in the state the next one needs.

⚠️ **Before you start: use a device that Obelisk has not seen moving in the last hour.** The app
notes when it sees 5 knots or more, or a flight being recorded, and keeps that note for an hour.
Inside that hour every launch offers Continue at once, with the line "The aircraft is in use, so
signing in can wait." Inside an hour of 30 knots the sign-in screen is not shown at all. A drive
to the airfield with Obelisk open counts, and so does step 13 of this script, which is last for
that reason. So steps 1, 2, 3, 4, 7 and 10, and the first half of step 11, will look like failures
on a device that has just been in a car (step 3 shows the "in use" line where it expects the
no-connection one), when the app is doing what it was built to do. Either:

- leave the device still for over an hour, with no flight recording running. A recording renews
  the note every fifteen seconds for as long as it runs. A speed remembered from before the stop
  does not, so Obelisk may stay open; closing it is the simple way to be sure; or
- delete Obelisk and install it again. The note is kept with the app's settings and goes with
  them. The registration record is kept in the Keychain as well and is expected to stay.

No Debug argument clears the note, and the pass is on a Release build anyway.

**0. The server, before any device.**

```bash
curl -sI https://obeliskaerospace.com/api/version
```

It must answer `200`, with no `location:` header sending the request to another host. `-I` sends a
HEAD, and a server may answer HEAD and GET differently, so ask the way the app does as well:

```bash
curl -s -o /dev/null -w '%{http_code} %{num_redirects} %{url_effective}\n' -L https://obeliskaerospace.com/api/version
```

```bash
curl -s https://obeliskaerospace.com/api/version
```

The second command should print `200 0 https://obeliskaerospace.com/api/version`: a 200, no
redirects, the same address. A redirect that stays on `obeliskaerospace.com` is tolerated by the
app; one that ends on any other host, `www.` included, is not. The third command must print the
JSON the app already reads for its update check (`AppUpdateRule.Site` in `Core/AppUpdate.swift`):
a `version` that is a string and a `build` that is a number, with `minIOS`, `channel` and
`releaseNotes` either strings or absent. A `build` in quotes does not decode.

⚠️ **THIS ROUTE NOW HOLDS THE REQUIREMENT UP.** The app counts the server as reachable only for
a `200` from that same host, under 512 KB, that decodes as that record, inside six seconds. A
redirect to `www.`, a maintenance page, a 404 after a deploy, or one field of the wrong type, and
every device reads "no connection", offers Continue at once, and **nobody ever meets the wall.**
Nothing on screen says so and no pilot is locked out, so nobody will report it. Signing in still
works when this route is broken, so a successful sign-in with the demo account does not prove it
is healthy. The website is not in version control (`APP_STORE_SUBMISSION.md` §4). Check this route
after every deploy of it.

**1. A device that has never signed in.** Install the build. The sign-in screen is up at the first
frame, and on a first launch the iOS Location question comes up over it; allow it. ⚠️ Deleting and
reinstalling on a device that HAS signed in is not expected to show the screen: the Keychain half
of the record, and the session token beside it, normally outlive a reinstall. Nobody has measured
that on the export-signed build (§7). Use a device that has never held an account, or sign out in
the app first and relaunch.

**2. Outdoors, standing still, with a connection.** Under the form the screen says "Checking the
connection and GPS…", and then "This device has a connection and is not moving. Sign in or create
an account to continue." No Continue button. While it stands like that, check three things nothing
automated can:

- **Nothing behind it takes a touch.** Tap along the bottom edge where the tab bar is, and where
  the map's buttons are. Nothing changes.
- **VoiceOver does not reach behind it.** With VoiceOver on, swipe through the screen: the title,
  the form and the line under it, and nothing of the map or the tab bar.
- **The line under the form stays visible with the keyboard up.** Tap the Email field. On an
  iPhone do it in portrait and in landscape. The form should still be usable above the keyboard,
  and dragging the form down should put the keyboard away. Nobody could confirm this layout
  without a device. On an iPad with a hardware keyboard, also press Tab from the password field
  and see that focus does not move to something behind the screen.

If Continue appears at this step, read the line under it before concluding anything:

- "The aircraft is in use, so signing in can wait." The device moved with Obelisk open in the
  last hour (see the warning above), or a recording that was cut off or an engine-out engagement
  is still on the books: continue, save or discard the recording or end the engagement, and
  relaunch.
- "Obelisk cannot reach the account server from here." Go back to step 0.
- "Obelisk cannot confirm that the aircraft is parked." The position did not settle in time. Go
  to §6.
- "Signing in did not go through." A sign-in attempt in this launch failed without the server's
  answer, or three were refused. Relaunch.

**3. Airplane mode, relaunch.** Continue appears at once, over "Obelisk cannot reach the account
server from here. Obelisk will ask again the next time it opens." Tap it. The map and every tab
work. Relaunch: the sign-in screen is back.

**4. Three refusals.** Airplane mode off, relaunch, and wait for the "Sign in or create an account
to continue" line. **Switch the form to Sign in first.** A device that has never signed in opens on
Create account, and a made-up address there creates an account, which is step 5 done by accident.
Enter any address and a wrong password of eight characters or more, and tap Sign in three times.
After the first two the form shows the server's refusal and nothing changes under the form. On the
third, Continue appears over "Signing in did not go through. Obelisk will ask again the next time
it opens." Do not tap it. Relaunch for a clean screen. (If Continue appears earlier, over "Obelisk
cannot confirm that the aircraft is parked", GPS did not settle; relaunch and try again.)

**5. Create an account on the sign-in screen**, by email. The screen goes away. Settings shows the
account. (Create one with Sign in with Apple at step 7, where the sign-in screen is up again: use
the Apple button there in place of signing in with the email account. Steps 8 onward work with
either.)

**6. Relaunch.** No sign-in screen. **Relaunch in airplane mode.** No sign-in screen.

**7. Sign out, standing still**, with airplane mode off again and while the device is still
signed in from step 5. The alert says the sign-in screen returns the next time Obelisk opens. The
app keeps running. Relaunch: the sign-in screen is up. **Sign in again**, so that the next step
has a session to end.

**8. End the session without touching the device**: delete its session on the server. (Changing
the password on the website is expected to end it too, but nobody has checked that the server
does.) Relaunch on the ground with a connection, standing still. Still no sign-in screen; Settings
says "Signed out · sign in again". ⚠️ **If the sign-in screen appears here, stop. That is a
registered pilot behind a wall, and it does not ship.**

**9. A dead session at the moment of Delete account.** New behaviour, never run. Sign in again
at Settings → Account, with an account made for the purpose, and stay on the Account page. Delete
that session on the server, from another machine. Keep Obelisk in front and the screen awake
while you do: the app re-reads the account every time it comes back to the foreground, a lock or a
trip to another app included, and so does leaving the Account page and coming back. Either ends
the session before Delete can be tapped, which is step 8 again; if the page has already turned
into the sign-in form, sign in and start this step again. Then tap Delete account and confirm.
The page turns into the sign-in form and says "Sign in again to delete your account." The `users`
row is still there on the server. Relaunch: no sign-in screen.

**10. Delete account**, on that same account: sign in again at Settings → Account, then Delete
account, standing still. The alert says an account will be needed the next time Obelisk opens. The
app keeps running, and the `users` row is gone on the server. Relaunch: the sign-in screen is up.

**11. The upgrade paths.** These are decision 3 and the back-fill, and nothing else tests them.
Do them now, while the record on this device says "deleted", or on a device that has never held
an account.

- *Never signed in.* Install the build that is live today. **Before updating, open Settings →
  Account in the live build and confirm it shows the sign-in form.** A session token left in the
  Keychain by an earlier install signs the live build in by itself, and such a device is then
  correctly not asked, which would read as this step failing. The live build must also never have
  been signed into on this install: see the third case. Then update to this build: the sign-in
  screen is up.
- *Signed in.* Install the live build, sign in, then update: no sign-in screen.
- *Signed in, then signed out, on the live build.* Update: no sign-in screen, and Settings says
  "Signed out · sign in again". Expected, and a limit on decision 3: the old build left no record
  of that sign-out, so it cannot be told from a session the server ended, and the device counts as
  registered until the pilot signs in and out again on this build.

**12. The App Review demo account.** Step 11 leaves the device signed in, so sign out first,
standing still. Settings → Account then shows the sign-in form; sign in with the demo account
there. It is in App Store Connect and nowhere in this repository. This checks that the site is up
and the login route accepts the account. It does not check `/api/version`; step 0 does.

**13. Moving, as a passenger in a car**, on a device with GPS. **Last on purpose: it leaves the
device offering Continue at once for the next hour.** Sign out of the demo account first,
standing still, and relaunch, so the device is at the sign-in screen. From 5 knots (about 6 mph)
Continue is offered at once, over "The aircraft is in use, so signing in can wait. Obelisk will
ask again the next time it opens." At 30 knots (about 35 mph) the screen takes itself away, and
neither What's New nor the chart offer comes up over the map while the car is moving. Relaunch
within the hour: no sign-in screen at all. Then sign in, and at the same speeds open Settings →
Account: Sign out and Delete account are greyed, with "Sign out and Delete account are not
available while the aircraft is moving. If the aircraft is parked, close and reopen Obelisk."

---

## 6. Device matrix: does Continue appear?

Whether the screen holds firm depends on what each device's position can prove, and that has not
been measured on anything. Fill this in. Every row is a fresh launch of the signed build, on a
device that has not registered, standing still, with a working connection, Location allowed.

⚠️ **And on a device Obelisk has not seen moving in the last hour.** For an hour after the device
has moved at 5 knots with Obelisk open, the screen offers Continue at once, and for an hour after
30 knots it is not shown at all. A row filled in during that hour records the note, not the GPS.
So do not fill this in straight after step 13 of §5, or after a drive with Obelisk open. Use a
device that has been still for over an hour, not recording a flight, or delete and reinstall first.
If the line under Continue reads "The aircraft is in use", the row does not count.

| Device | Where | Expected | Observed | Seconds until Continue, and the line under it |
|---|---|---|---|---|
| Wi-Fi-only iPad | indoors | Continue appears (position too coarse to prove parked) | | |
| Wi-Fi-only iPad | outdoors | Continue appears, most likely | | |
| Cellular iPad | indoors | not known | | |
| Cellular iPad | outdoors, sky view | no Continue | | |
| iPhone | indoors | not known | | |
| iPhone | outdoors, sky view | no Continue | | |
| Any of them | Precise Location switched off | Continue appears (a blurred position is not trusted) | | |
| Any of them | first launch ever, with the Location question on screen | not known: see below | | |

Three things in the timing are worth knowing before reading the results:

- **The margin outdoors is finite.** The screen waits twenty seconds for both proofs, and the parked
  proof needs fixes eight seconds apart. So the first fix good enough to count has to arrive within
  about twelve seconds of the screen appearing. A GPS that takes longer to settle hands the pilot
  Continue, and a button once offered stays. If "outdoors, sky view" shows Continue more often than
  not, the requirement is soft on every device, not only on the ones below, and the numbers to look
  at are `windowTicks`, `parkedDwellS` and `parkedFixes` in `AccountGate.ExitWatch.Config`.
- **The first launch waits for the Location answer, but not for ever.** While iOS has its Location
  question up, the twenty seconds do not run. A forty-five-second limit still does, so a pilot or a
  reviewer who reads that question slowly gets Continue.
- **Losing the connection does not show at once.** With the screen holding firm, switching to
  airplane mode can take up to about ninety seconds to bring Continue up: the last answer from
  the server is good for sixty, and the next ask has to fail. Going to the Home screen and back
  ends the wait sooner, because that throws both proofs away.

---

## 7. The honest limits

Said plainly, because the listing and the review notes must not claim more than this.

**A pilot who does not want an account can continue without one.** Any of these leads to the
Continue button:

- airplane mode, or no connection;
- Location switched off for Obelisk, or never allowed, or Precise Location switched off;
- a device whose position is too coarse to prove it is parked, which is most Wi-Fi-only iPads and
  many launches indoors on anything;
- having had Obelisk open while moving in the last hour, a car included;
- one speed reading of 5 knots or more while the screen is up, a GPS glitch included. That offers
  Continue for the rest of that launch, and for every launch in the next hour if the
  fifteen-second note caught it;
- three wrong passwords.

That softness is the price of invariant 4, and invariant 4 is the reason the app may be opened in
flight at all. The requirement is firm for a pilot standing still with a connection and a good
position, on a device the app has not seen moving in the last hour, and it asks again at every
launch. It is not airtight and was not built to be.

**A hover, or a spoofed standstill, with a working connection is read as parked.** The parked
proof is position and speed, not altitude. A helicopter in a hover with data coverage, or an
aircraft whose GPS is being spoofed to a fixed point while it has a connection, satisfies both
proofs, and on a device that has not registered the sign-in screen then stands with no Continue
button until one of the proofs lapses. If Obelisk was running earlier in that flight it noted the
movement, and a relaunch within the hour offers Continue at once. So what remains is the first
launch of the flight, in a hover or under spoofing, on a device that has never registered. A
registered device never sees the screen, and that is the mitigation: register on the ground.

**The screen can hold for up to about ninety seconds after the connection has gone.** Only while
the device is parked, in the foreground, and unregistered. §1 has the arithmetic. It ends by
itself.

**The forty-five-second limit starts again after a trip to the background.** A pilot who leaves
and returns while the Location question is unanswered waits again. Any sign of movement still
offers Continue at once, so this lengthens a wait on the ground and nothing else.

**Sign out and Delete account can be refused while the aircraft is parked.** "Moving" keeps the
last speed GPS gave. After a taxi or a flight, in a hangar or an FBO where fixes carry no speed,
both stay unavailable until a fix under 5 knots arrives or the app is closed and reopened. The
page says so. It is not a wall in front of the app, and it does not touch the sign-in screen, but
in-app deletion is something App Review exercises, so it is worth knowing.

**A sign-out that overlaps the start of a taxi does not bring the sign-in screen back.** §1, under
Sign out and Delete account. Nothing tells the pilot. It was chosen over the alternative, a
sign-in screen at a relaunch in the climb.

**The note of recent movement trusts the device's clock.** A stamp counts for an hour either side
of it, so a clock set back can make the note vouch for up to two hours in all. It can only open.

**The server route can silently switch the requirement off.** §5, step 0. `/api/version` must
answer `200` with the JSON the app already expects and with no redirect to another host, or nobody
ever meets the wall.

**The reviewer needs a working sign-up path.** A reviewer standing still with a connection is at
the wall. They get past it with the demo account, or by creating an account on the screen. So,
before submitting: the demo account exists and signs in on this build; sign-up is open and needs
no email verification; the Google button answers sensibly in production or is known not to
(`APP_STORE_LISTING.md` §5); and "Forgot your password?", which opens the website, lands on a page
you have looked at, because it is now one tap from the first screen.

**Whether Apple accepts a required account in a build that sells nothing is not settled here.**
The older documents cited a guideline subsection for forced registration from memory, and this
file does not replace it with another number, because subsections are renumbered and reworded.
**Read the live guideline text before submitting, the whole data-collection section and not one
clause.** A review of this change opened the live page on 2026-12-31 and reported that the
sign-in rule sits under a different subsection from the one the older text cites, that it turns
on whether the app has significant account-based features, and that a second clause, about apps
asking for basic contact information such as a name and an email address, bears on a required
email account as well. Confirm each of those on the page; do not take them from here. The review
notes say what the binary does and give the one true reason. They do not argue the guideline.

**The Location purpose string does not say what the review notes say.** The review notes now tell
Apple that Location is also used, on the device, to tell whether it is stopped before the app
insists on signing in. `NSLocationWhenInUseUsageDescription` in `ios/project.yml` still reads
"Obelisk shows your aircraft's position on the chart map using your device's GPS." A reviewer can
hold the two side by side, and on a first launch iOS shows that string over the sign-in screen.
**Update the string before submitting.** This change did not edit `project.yml`, on purpose, so it
is the owner's to do; `APP_STORE_LISTING.md` §5 has a suggested wording.

**The website was written for an optional account, and nobody has re-read it.** The privacy
policy, the landing page and the sign-up page are not in this repository and could not be reached
from the session that wrote this. The policy is linked from App Store Connect and from the
sign-in screen. If any of them says the account is optional, or that the app sends nothing until
you sign in, a reviewer reads the opposite of the binary one tap from the first screen.

**Existing pilots were told the account was optional.** The build-113 note said so, and so did the
store page. They will meet the sign-in screen at the first launch on the ground with a connection,
and the What's New sheet that explains it waits until the screen has gone. There is no way to warn
them in advance from inside this build. (The build-113 note itself has been reworded as history,
so Settings → About no longer says in the present tense that an account is optional.)

**Things nobody could check from here:**

- Nothing was compiled. Every statement in §1 is what the code reads as doing, not what a device
  has been seen to do.
- What `NWPath`, the Keychain and Core Location actually report on a cockpit Wi-Fi with no
  internet behind it, a captive portal, or a device before its first unlock. The design does not
  trust any of them to say "online", which is why it asks the server a real question.
- Whether Keychain items survive delete-and-reinstall on the export-signed build. Steps 1 and 11
  of §5 assume they do.
- Whether the app can be started before the device is first unlocked, and what the Keychain then
  says about an item that exists and one that does not. By reading, that launch opens and writes
  nothing.
- The server. Which statuses and bodies the sign-in routes return for a fault that is not the
  pilot's; what makes `DELETE /account` answer 401; whether `/api/version` is served by the same
  deployment as the sign-in routes; whether a password change ends a session. The website is not
  in this repository. The three-refusal rule is there so that the first of these cannot hold a
  pilot at the screen whatever the answer is.
- The sign-in screen's layout with the keyboard up, VoiceOver behind it, and hardware-keyboard
  focus on an iPad. §5 step 2. If Tab does reach a field behind the screen, do not fix it by
  disabling the root: sheets inherit that, and the recovered-flight sheet cannot be swiped away.
- The App Store screenshots and promo images under `ios/docs/appstore`. If any shows the Settings
  row with "· optional" on it, or the old sign-in notice, it is stale.

- **A pilot who signed in and then signed out on 1.0 or 1.0.1 is not asked.** That sign-out left no
  record, so it cannot be told from a session the server ended, and the device counts as
  registered until the pilot signs in and out again on this build. Decision 3 gives way to
  decision 2 here on purpose: the other reading walls a pilot whose session the server ended.

---

## 8. Release-cut steps deliberately NOT done

Each of these needs a fact that is not in the repository.

**1. The build number.** Ask App Store Connect, never the local `build/` directory
(`RELEASING.md` §4, and the trap is written up in `APP_STORE_SUBMISSION.md` §2.3).

**2. The version.** `MARKETING_VERSION` in `project.yml` is `1.0.1` and was not touched. If App
Store Connect shows 1.0.1 approved or live, its train is closed and this build must go out on a
higher version, or the upload is refused at export (`RELEASING.md` §4). Bump it then, and use the
same string in the release note below.
⚠️ If it turns out 1.0.1 never went to the App Store, do not bump, and stop to think: this build
would then also be what carries builds 118 to 122 to App Store pilots, including build 121's
corrected approach minimums. An argument with App Review over the account requirement would hold
that correction back with it. In that case consider submitting the current build first.

**3. The What's New entry.** Not added, because `WhatsNewTests` pins the build list and an entry
with a guessed number is worse than none. Add this at the top of `WhatsNew.releaseNotes`, with the
two placeholders filled in, and move the three pins in `WhatsNewTests` (the full build list,
`releaseNotes.first?.build`, and the visible list). The icons are ones the file already uses. The
placeholders are Xcode's own, so the entry does not compile until both are replaced.

```swift
        ReleaseNote(
            build: <#the number App Store Connect gives this build#>, version: <#"1.0.1", or the bumped version, in quotes#>,
            headline: "Obelisk now needs an account",
            highlights: [
                WhatsNewHighlight(
                    icon: "person.crop.circle",
                    title: "Sign in once on each device",
                    detail: "Obelisk now needs an Obelisk account, because your plan is held on it. Nothing is sold in this version, and every feature is unlocked. If you signed in on an earlier version, this device is already set and you will not be asked."),
                WhatsNewHighlight(
                    icon: "airplane.departure",
                    title: "It will not lock you out in the air",
                    detail: "Once this device has signed in, Obelisk does not ask again, with or without a connection, even after your session ends. On a device that has not signed in, the sign-in screen offers Continue without signing in whenever Obelisk cannot reach the account server, cannot confirm that the device is stopped, or the aircraft is moving or was within the last hour, and at 30 knots it takes itself away. Obelisk then asks again the next time it opens."),
                WhatsNewHighlight(
                    icon: "lock.rotation",
                    title: "Sign out and Delete account wait for the ground",
                    detail: "Both are unavailable while the aircraft is moving. If Obelisk says it is moving when it is parked, close and reopen Obelisk. After either one Obelisk keeps running, and the sign-in screen comes back the next time it opens."),
            ]),
```

**4. "What's New in This Version" in App Store Connect.** Plain text, for the same release:

```
Obelisk now needs an Obelisk account, because your plan is held on it. Nothing is sold in this version, and every feature is unlocked.

Sign in once on each device. After that Obelisk does not ask again, with or without a connection. If you signed in on an earlier version, you will not be asked.

Obelisk is used in flight, so on a device that has not signed in yet the sign-in screen offers "Continue without signing in" whenever it cannot reach the account server, cannot confirm that the device is stopped, or the aircraft is moving.
```

If this release also carries other work, that work goes above this, not instead of it.

**5. App Store Connect, before submitting.** In this order:

1. **Update the Location purpose string** in `project.yml` so that it covers what the review notes
   say Location is used for (§7, and `APP_STORE_LISTING.md` §5). It has to be in the build that is
   submitted, so it comes first.
2. **Re-read the live website**: the privacy policy, the landing page and the sign-up page. They
   were written when the account was optional, the site is not in this repository, and nobody
   checked them for this change. Look for "optional", "no account needed" and "nothing is sent
   unless you sign in".
3. Paste the description (`APP_STORE_LISTING.md` §2) and the review notes (§5). Both are also in
   `docs/appstore/PRODUCT_PAGE.txt`, unwrapped; regenerate it if the markdown changes:
   `python3 ios/Tools/build_product_page.py ios/APP_STORE_LISTING.md ios/docs/appstore/PRODUCT_PAGE.txt`
4. Tick **Sign-in required** and enter the demo account, created on the live site.
5. App Privacy: no answer changes. The data types and answers are the ones already published.
   The policy those answers link to is item 2.
6. Read the live guidelines on accounts and on purpose strings, the whole section, with more than
   one clause in mind (§7).
7. Look at the screenshots that will be uploaded for "· optional" on the Settings row and for the
   old sign-in notice.
8. Run §5 on the signed build, and fill in §6.

**6. The bundle.** A submission also means the nav cycle in force and a fresh almanac
(`RELEASING.md` §1 and §2). Nothing in this change touched either.
