# Obelisk — App Store submission checklist

Written 2026-10-30, in the pass that renamed the app to **Obelisk** and gave it accounts.
Pairs with `RELEASING.md` (what to refresh before a build) and `RECOVERY.md` (how to ship from a
bare machine). This file is about what Apple needs, and what is still missing.

All of it sits on **`main`**, rebased onto `origin/main` at `16ad620` — which brought the Avoid
layer, the turnback briefing, and the Keychain/install-id fix (PR #16) that `AccountStore` now
builds on. The rename sweep was re-run over that new code. Pushed to `origin/main` on 2026-10-31
as `313317e`, so build 112's source is on GitHub.

---

## AN ACCOUNT IS NOW REQUIRED — 2026-12-31

**This file was written for a build in which the account was optional, and it told Apple so.** The
owner has since decided that an Obelisk account is required. The change is described in
`HANDOFF_ACCOUNT_REQUIRED.md`; what it means for a submission is here.

What the app does, exactly:

- **On a device that has registered an account, it never asks again.** Not with no connection, not
  after the session has ended on the server. Only the pilot's own Sign out or Delete account brings
  the sign-in screen back, and then at the next launch.
- **On a device that has not, the sign-in screen appears at launch.** It offers "Continue without
  signing in" when the app cannot reach the account server, cannot confirm the device is stopped,
  the aircraft is moving or has moved in the last hour, or signing in did not go through (an
  attempt the server did not answer, or three attempts refused). It takes itself away at
  30 knots, and it is not shown at all on a launch within an hour of 30 knots. It does not "open
  without asking" with no connection: the screen appears, and the pilot taps Continue.
  `HANDOFF_ACCOUNT_REQUIRED.md` §1 is the exact statement.
- **The one reason given is that the pilot's plan is held on the account.** Nothing is sold in this
  build and every feature stays unlocked: `EntitlementStore.resolve()` is untouched.

Before the first build that carries this is submitted:

1. **Paste the new description paragraph and the new review notes** from `APP_STORE_LISTING.md` §2
   and §5. The old notes say "SIGNING IN IS OPTIONAL — PLEASE TRY IT BOTH WAYS".
2. **Tick "Sign-in required" and supply a demo account**, created on the live site and typed into
   App Store Connect. ⚠️ **Never commit it: this repository is public.** `APP_STORE_LISTING.md` §5.
3. **App Privacy: nothing to change.** The same four data types, with the same answers. Only the
   reason behind three of them changed (`APP_STORE_LISTING.md` §4), and the manifest's comment with
   it.
4. ⚠️ **Read the live App Review guidelines on accounts, the whole data-collection section and not
   one clause.** This file still quotes a subsection number for forced registration (§3, below)
   and gives two more for purchase links (§3, 3.1.1 and 3.1.3(b)). All were written from memory;
   the one it used to give for account deletion has been removed. Treat none of them as fact. A review of this change
   reported that the sign-in rule sits under a different subsection from the one cited, and that
   **more than one clause applies** to an app that makes an email account a condition of use.
   `APP_STORE_LISTING.md` §5 says what was reported. What the text asks of an app that requires an
   account in a build that sells nothing is the owner's to read before submitting, not this
   file's to assert.
5. **Update the Location purpose string before the build is archived** (it is compiled in). The review notes now tell Apple that
   Location is also used to tell whether the device is stopped before the app insists on signing
   in. `NSLocationWhenInUseUsageDescription` in `project.yml` still says only that position is
   shown on the chart. The change that made the account required left `project.yml` alone on
   purpose, so the string is the owner's to change (`APP_STORE_LISTING.md` §5 has a suggestion).
6. **Re-read the live website's privacy policy, landing page and sign-up page.** They were
   written when the account was optional, the website is not in this repository, and nobody
   checked them for this change. The policy is linked from App Store Connect and from the sign-in
   screen. Look for "optional", "no account needed" and "nothing is sent unless you sign in".
7. **Run the manual account pass on a signed device** (`RELEASING.md` §3). Its first step is a
   `curl` of `https://obeliskaerospace.com/api/version`: if that route does not answer 200 as
   itself, nobody ever meets the sign-in requirement, and nothing on screen says so. Signing in
   with the demo account does not catch that; only the `curl` does.
8. **The release note and the version are not done.** No What's New entry was added and
   `MARKETING_VERSION` was not touched, because the build number has to be read from App Store
   Connect and the version depends on whether 1.0.1 is live. The prepared text is in
   `HANDOFF_ACCOUNT_REQUIRED.md` §8.

Everything below this line is older. Where it says the account is optional it has been marked,
not deleted, because the reasoning is what somebody will want when they ask why this changed.

---

## SUBMITTED — 2026-11-11

**Version 1.0 is `WAITING_FOR_REVIEW` with build 116 attached.** Read back from the App Store
Connect API, not taken from the submission screen: `appStoreState: WAITING_FOR_REVIEW`, attached
build `116`, submission record present. Everything below this line is the pass that got it there and
is kept for the next release rather than for this one.

### What to watch while it is in review

1. ⚠️ **THE BUNDLED NAV CYCLE EXPIRES 2026-11-26.** Cycle 2611 was current at submission. The
   bundle is only the floor — `NavDataLibrary` updates procedures, airports and the plate index
   over the air — so a connected device is never stuck with it. But a first launch with NO signal
   after 26 November opens on an expired-data banner. **If review runs past that date, re-bundle
   (§1–§2) and upload a replacement build** rather than letting it go live that way.
2. **Digital Services Act trader status.** Account-level and still unset at submission. Without it
   the app can be withheld from sale in the EU regardless of how review goes. Note that Apple
   publishes a trader's contact details on the EU product page.

### Known gaps, deliberately shipped

- ~~**Builds 112–115 have no release notes.**~~ **Closed: entries for 112 to 115 were added
  afterwards.** The build-113 entry is the one that announced accounts; it was reworded on
  2026-12-31 to say the account was optional then and is required now. The rest of this bullet is
  kept as history. Build 116's entry covers only what is new since 115,
  because a tester on 115 already has that work. The gap means the Obelisk rename and icon, accounts
  with sync (optional at the time, required now), the convective-weather work and ownship on
  airport diagrams were never announced to anyone. Either back-date entries (the array allows gaps)
  or decide in writing that it stays unannounced.
- **The LZ hazard veto is gated and unmeasured.** Behind `diagnosticsEnabled`, so no pilot sees it.
  It ships inert. Only `lz/eval_groundtruth.py --gate` against real OSM ground can vouch for it, and
  that has never been run against the change.
- **No foldable screenshot set.** Xcode 26.6 and the iOS 26.5 runtime have no foldable device type,
  so there is nothing to capture one on. See the screenshot section.

---

## 0. The short version

The app **builds, passes its suite, and is structurally ready**. The nav data is current again
(§2.1). Checked against App Store Connect on 2026-10-30, most of what this file listed as blocking
is already done:

| Was listed as blocking | Actual state |
|---|---|
| Rename the ASC record | ✅ already **`Obelisk EFB`** — the name `Obelisk` was evidently taken |
| Enable Sign In with Apple on the App ID | ✅ already on — `APPLE_ID_AUTH` is in the App ID's capabilities |
| The agreement 403 | ✅ cleared — the API returns 200 |
| Build number | ✅ **116** — uploaded 2026-11-08, `VALID`, read back from ASC. See §2.3 |
| The website | ✅ live, **including the new native auth routes** — see §2.4 |

**Nothing on this list is blocking any more.** The build is on TestFlight and the listing can be
filled in. Screenshots are generated too, at exact device sizes, five each for both required
classes, reproducible with `Tools/appstore_screenshots.sh`:

| Set | Size | Simulator | Slot |
| --- | --- | --- | --- |
| `docs/appstore/iPhone-17-Pro/` | **1206×2622** | iPhone 17 Pro | **the iPhone slot ASC asks for** |
| `docs/appstore/iPad-Pro-13-inch-M5/` | 2064×2752 | iPad Pro 13-inch (M5) | the iPad slot |
| `docs/appstore/iPhone-17-Pro-Max/` | 1320×2868 | iPhone 17 Pro Max | 6.9" — kept, not what ASC asked for |

⚠️ **THE iPHONE SLOT IS 6.1"/6.3", NOT 6.9".** App Store Connect asks for **2556×1179 or
1179×2556, and 2622×1206 or 1206×2622**. A 6.9" set at 1320×2868 is not one of them and the upload
is refused. 1206×2622 is what an **iPhone 17 Pro** or **16 Pro** produces; 1179×2556 is the 15 Pro
generation. The Pro MAX is the trap — one word in the device name, and a set that cannot be
uploaded. Shoot the plain Pro.
**Re-shot 2026-11-11 from build 116's code**; the previous set was from 30 October and predated
NRST moving into the top bar, chevron traffic, the aircraft editor and the iPhone layers-panel fix.

**DECIDED 2026-11-11: ship without the foldable set.** The two required families are done and
the foldable is not being chased for 1.0. Why it cannot be done here, for whoever revisits it:

⚠️ **THE FOLDABLE ("iPhone Duo") SET CANNOT BE SHOT ON THIS MACHINE.** Xcode 26.6 with the iOS
26.5 runtime knows no foldable, dual-screen or flip device type at all — its newest iPhone is the
17 Pro Max. So there is no simulator to capture one on. Three honest ways forward, in order:
1. **Check whether App Store Connect actually requires it.** Apple needs one iPhone size and one
   iPad size; a family showing "0 of 10" is not necessarily blocking. If it is optional, submit.
2. **A newer Xcode plus its runtime**, if the device type ships in one. Then
   `SIM="<the device>" bash Tools/appstore_screenshots.sh` produces the set like any other.
3. **A physical device.**

⚠️ **DO NOT RESIZE THE 6.9" SET TO FIT.** Apple rejects off-spec dimensions, and a foldable's
aspect ratio is not the 6.9"'s — upscaling would letterbox or distort, and it would be a picture of
a layout the app never renders on that device.

What is left is the ordinary submission work in §3–§7 of `APP_STORE_LISTING.md`: the **App Privacy**
answers, the subtitle, and the review notes. Every asset that work needs is now generated:
`docs/appstore/PRODUCT_PAGE.txt` (every field, unwrapped and measured), the two screenshot sets,
and the promotional artwork — see below, because which set to upload is now a decision, not a path.

### The other App Store Connect sections: what is NOT needed, and why

Three things that look like blockers and mostly are not. Checked 2026-11-11.

**Digital Services Act → YOU DO NEED THIS, if you sell in the EU.** Account-level, not per-app, and
nothing to do with the code. Apple needs a declared trader status and verified contact details, and
without them your apps are removed from sale in the EU and payments can be held. It needs the real
registered details of Obelisk Aerospace LLC, so it is yours to fill in, not something this repo can
answer. ⚠️ For a trader, Apple PUBLISHES that contact information on the EU product page — use an
address and phone you are content to have shown publicly.

**Regulated Medical Device → not applicable.** The declaration is triggered by the Medical or
Health & Fitness categories, or by answering "frequent" to *Medical or Treatment Information* in the
age questionnaire. Obelisk is **Navigation** primary, **Weather** secondary, and the questionnaire
answer is **None** (§ above). Aviation weather and safety-of-flight advice are not medical
information. Nothing to declare — but note this is downstream of the category and the rating, so if
either ever changes, re-read this.

**App Store Server Notifications and the App-Specific Shared Secret → not needed.** Both exist to
carry in-app purchase and auto-renewable subscription events, and **this build has no in-app
purchases at all**: there is no `import StoreKit` anywhere in the target, StoreKit is not linked in
`project.yml`, and every mention of it in the source is a COMMENT about a rail that has not landed
("When the StoreKit rail lands (M3)…"). Billing is on the website through Stripe. Both become
relevant the moment that rail ships — and `InstallIdentity` already records the reason the
`appAccountToken` has to be set at purchase time rather than backfilled.

---

### "Unable to Add for Review" — the five blockers, answered

Hit on 2026-11-11 with the screenshots and artwork already uploaded. All five are App Store Connect
fields; none is a code change. In the order the error lists them:

**1. Content Rights Information** — App Information → Content Rights.
"Does your app contain, show, or access third-party content?" → **Yes**, then confirm you hold the
necessary rights. The basis, if anyone asks:
- FAA data (CIFP, NASR, d-TPP, TFRs) and NOAA/NWS weather are **US Government public-domain works**.
- NASA EONET and NASA POWER likewise; the app already shows the acknowledgement NASA asks for, and
  states that NASA does not endorse Obelisk.
- Live traffic is **adsb.lol**, attributed in-app (`ADSBService.attribution`).
- The avoid map's transmission-line layer is **OpenStreetMap-derived and carries ODbL attribution**.

**2. Privacy Policy URL** — App Privacy.
`https://obeliskaerospace.com/legal/privacy` — **verified 200 on 2026-11-11**, as is the root used
for Support and Marketing URLs.

**3. Age ratings** — App Information.
Answer **None** to every content item; the result is **4+**. Two that are worth getting right
rather than guessing:
- **Unrestricted web access → No.** There is NO in-app browser: no `WKWebView`, no
  `SFSafariViewController` anywhere in the target. The only outbound links — a TFR detail page, the
  privacy policy, the terms — go through `UIApplication.shared.open` / `openURL`, which backgrounds
  Obelisk into Safari. Answering Yes here would raise the rating for a browser the app does not have.
- **User-generated content → No.** Notes and the logbook are local to the device and are never
  shared between users. (Cloud sync is disabled in this build, and would go to the pilot's own
  private database in any case — see §4.)

**4. Primary category** — App Information.
Primary **Navigation**, secondary **Weather**. Copyright `2026 Obelisk Aerospace LLC`.

**5. App Privacy practices — "an Admin must provide" this.**
The answers are in `APP_STORE_LISTING.md` §4, with the click path. ⚠️ READ THE ROLE REQUIREMENT IN
THAT ERROR: App Privacy can only be completed by an **Admin** (or Account Holder) on the team. A
Developer or App Manager cannot, and the submission stays blocked no matter how correct the answers
are. If you are not Admin, this is the one item that has to be done by someone who is.

---

### Promotional artwork: upload the APPROACH set

**`docs/appstore/promo-approach/`**, chosen 2026-11-11 over the enroute alternative in
`docs/appstore/promo/`. It shows KATL's ILS 08L plate georeferenced on the moving map with
LARII/JAAJJ/BAZAR/SCHEL flown as the active route and the airplane on the 095 course — the one
capability a pilot recognises at a glance. The enroute set stays built as the alternative.

**Four files, not five.** App Store Connect accepts 5244x2950 for BOTH the header and the search
placement, so it is emitted once as `promo-5244x2950.png`; upload that same file to either.

| File | Placement |
| --- | --- |
| `promo-5244x2950.png` | header or search — the size ASC takes for both |
| `header-3840x1646.png` | header |
| `search-3840x2560.png` | search |
| `search-1920x1280.png` | search |

⚠️ **THESE ARE NOT IN GIT.** 64 MB of regenerable PNGs do not belong in a history, so both sets
are gitignored and the capture frames they are built from are committed instead. If the directory
is empty, rebuild it:
`~/CommSight/plate-georef-venv/bin/python3 ios/Tools/make_promo_art.py` — seconds, no simulator.
Re-shooting the frames themselves needs one: `SIM="<your iPad sim>" bash ios/Tools/promo_capture.sh`.

⚠️ **NO LOGO, NO TEXT, NO DEVICE FRAME, and that is not a style choice.** Apple prohibits all
three in featuring artwork; the first version of this asset was the Obelisk mark on black, which is
the prohibited element in the middle of the frame. `ios/Tools/make_promo_art.py` has the full rule.
⚠️ The prohibition list came from third-party ASO sources, not Apple's own page, which is
JavaScript-gated — check the live page in App Store Connect before uploading.

### Submit build 116

**Build 116 is the one to submit** — uploaded 2026-11-08 from `3674e3b` on a clean
tree, `VALID` in App Store Connect about five minutes later, read back from `GET /v1/builds` and not
inferred from the uploader. It is 114 plus the smaller avoid map, the logbook crash fixes, NRST in the
top bar, the aircraft editor, chevron traffic, the iPhone panel fits, and build 116's release note.
Its bundled nav cycle is still 2611, effective 2026-10-29 and expiring **2026-11-26** — current now,
but see the warning at the end of this section if review runs long.

The rest of this section is the 114 pass, kept because its reasoning still applies:

**Build 114 was the one to submit.** Uploaded 2026-11-02 from `3bbbe44` on a clean tree, and Apple
reports `VALID` — read back from `GET /v1/builds`, three minutes after upload, not inferred from
the uploader saying "Upload succeeded".

It exists because 113 predates three fixes found in testing on 2026-11-02. 113 is still on
TestFlight and still `VALID`; it is simply older than the code. What it is missing:

| | |
|---|---|
| Data activity | A paused category kept producing chart-download rows, because the map's chart loader and both prefetchers re-ask on every pan and a paused request was PARKED rather than refused — the row vanished with the next pan and an identical one took its place. There was also no way to stop one row: `cancel` refused running work and nothing in the UI called it at all. |
| Airport diagrams | Every airport diagram was a georeference miss, which hid ownship, ADS-B traffic and "Overlay on map" on the one chart a pilot reads while the aircraft is moving on the ground. The table now carries 890 of 925 diagrams. |
| Plate rotation | `build_plate_georef_embedded.py` had the clockwise/counter-clockwise rotation convention backwards from its first commit. Small on approach plates (the largest rotation in the table is 1.41°) and catastrophic on a diagram, which is routinely turned a quarter turn to fit a runway on a portrait page. All 9,898 approach rows are corrected. |
| Map ruler | New: two-finger tap to measure distance, time and bearing. |

The build number came from App Store Connect (`GET /v1/builds?filter[app]={id}&sort=-version`
reported 113 as the highest), never from the local `build/` directory. §2.3 has the trap.

⚠️ **THE BUNDLED NAV CYCLE EXPIRES 2026-11-26.** `RELEASING.md` §1's rule is to refresh the bundle
when you submit, and cycle 2611 satisfies that today. The bundle is only the floor — `NavDataLibrary`
updates procedures, airports and the plate index over the air — so a connected device is never stuck
with it. But a first launch with NO signal after 26 November opens on an expired-data banner, which is
exactly the state §1 describes finding on 2026-10-20. If review runs past that date, re-bundle and
upload a replacement build rather than letting it go live that way.

⚠️ **114 is a build whose BUNDLED DATA moved, not only its code.** `nav/plate_georef.json` gained
890 airport diagrams and had 9,898 approach rotations corrected, so it is `RELEASING.md` §1 that
governs it and not just the code review — the cycle still has to match `procedures.json` (both are
2611) and the coverage floors in `PlateGeorefTests` are what hold that.

**No App Review demo account was needed for 1.0, and one IS needed now.** For build 116 nothing was
behind a login: `EntitlementStore.resolve()` grants everything unconditionally and never consults
the account, and the one reference to `isSignedIn` outside the account screens picked an icon. So
Sign-In Information stayed unchecked. From the build that requires an account, a reviewer on a
stationary device with a connection is stopped at the sign-in screen, so the box is ticked and a
demo account is supplied. `EntitlementStore` still grants everything; it is the launch that changed,
not what an account unlocks. `APP_STORE_LISTING.md` §5 has the instruction.

---

## 1. What this pass did, and what was verified

### Verified on this machine

| Check | Result |
|---|---|
| `xcodegen generate` + Debug build (iPad Pro 13-inch M5) | ✅ succeeds |
| **Release** build, `generic/platform=iOS` | ✅ succeeds (the config the simulator loop never exercises) |
| Unit suite `ATCTranscribeTests` | ✅ **2,192 tests, 0 failures**, 9 skipped (`-only-testing:ATCTranscribeTests`, 2026-11-01) |
| The 9 skips | all environmental — speech models absent in an EFB build, Stratux hardware absent, and `InstallIdentityTests.testCohortSplitOnceThePaywallBuildIsSet` (expected: `paywallFirstBuild` is still 0) |
| Why the unit count moved 2,185 → 2,192 | the 7 in `AccountSignOutTests`, the first account tests in the repo. |
| UI suite `ATCTranscribeUITests` | ✅ **68 executed, 12 skipped, 0 failures** (`bash Tools/uitests.sh`, iPad Pro 13-inch M5, 21 min, 2026-11-01) |
| The 12 UI skips | 6 × `ConsoleUITests` (transcription compiled out of an EFB build) · 3 × `LZLayerUITests` (the `n33w107` landability pack is not in the simulator) · `ScreenshotTests` and `AppStoreScreenshotTests` (both opt-in) · `AvoidDownloadUITests` (opt-in, downloads ~1.5 GB) |
| Why the skip count moved 11 → 12 | `RELEASING.md` says a changed skip count must be explained, not counted. The new one is `AppStoreScreenshotTests`, added in this pass and gated on `APPSTORE_SHOTS=1`. |

### Read this before you trust a red UI suite

Two runs of the UI suite on 2026-11-01 reported 2 failures each, **and they were different tests
both times** — `WindOverlayUITests` on one, `LZLayerUITests` + `MapControlsUITests` on the other.
All of them were timeouts, not wrong answers, and the machine was carrying a load average of 22–25
with a leftover Simulator still booted from the screenshot run.

The measurement that settles it: `MapControlsUITests.testLayersMenuTwoColumnPanel` "failed" at
**905 seconds** and passes in **14.6** on an idle box. That is the same test on the same build.

`LZLayerUITests.testTheRankedListNamesSeveralDistinctPlaces` is worth its own line, because it
looks alarming and is not. Under load it died at line 506 inside its own *precondition* check —
"Timed out while evaluating UI query" — before it could reach the `XCTSkip` at line 524. On an idle
machine it gets there and skips cleanly, saying why: the `n33w107` pack is not in the Simulator.
`bash Tools/fetch_lz_pack.sh n33w107` gives that test its teeth back; nothing about shipping needs
it, since the landability layer is a developer preview behind the diagnostics unlock.

So: run the UI suite on a quiet machine, or do not believe it. `Tools/uitests.sh` says the same
thing in its own header about the day it was written.
| Invariant suites | ✅ `TranscriptionGateTests`, `EntitlementsPolicyTests`, `InstallIdentityTests`, `DownloadPolicyTests`, `BundledNavDataTests`, `PlateGeorefTests` all pass |
| Bundled nav data | ✅ refreshed to **cycle 2611** (effective 2026-10-29) — see §2.1 |
| **Build 114 on TestFlight** | ✅ uploaded 2026-11-02 from `3bbbe44`, Apple reports `VALID` — this is the build to submit. It carries the data-activity pause fix, the airport-diagram georeference, the plate rotation-sign correction and the map ruler. 113 and earlier predate all four |
| `CFBundleDisplayName` in the built `.app` | ✅ `Obelisk` |
| `PrivacyInfo.xcprivacy` in the built `.app` | ✅ present |
| Website `npm run build` | ✅ compiles, all 7 native auth routes registered |
| App icon | ✅ replaced with the site's obelisk mark, white on black; 1024×1024 **RGB with no alpha** (an alpha channel is an automatic rejection) |

### Accounts (new)

> ⚠️ **Superseded on 2026-12-31: an account is now required.** As written for 1.0, this section
> said: *"Optional sign-in, reachable only at Settings → Account. Nothing gates the flying surface:
> no launch wall, no modal, no `fullScreenCover` (invariant 5)."* That described build 116. From
> the build that requires an account, a device that has not registered opens on a sign-in screen.
> It is still not a `fullScreenCover` and still not a modal: it is a view laid over the app's root
> that the pilot can always get past when it cannot fairly be met, which is how it stays inside
> what invariant 5 is there to prevent. `HANDOFF_MONETIZATION.md` §7 says how it sits with
> invariants 1, 2 and 5. The account pages are also still at **Settings → Account**.

Three ways in:

- **Sign in with Apple** — native, via `ASAuthorizationAppleIDCredential`.
- **Google** — the website's existing OAuth flow in an `ASWebAuthenticationSession`.
- **Email + password** — the same scrypt-hashed accounts the website already uses.

All three land on **one `users` row**, shared with obeliskaerospace.com, so a pilot who signed up on
the web gets their existing account and subscription in the app rather than a duplicate.

New on the app side (`ios/ATCTranscribe/Core/Account/`, `ios/ATCTranscribe/UI/Account/`):

| File | What it is |
|---|---|
| `AccountAPI.swift` | the HTTP client, the wire types, and `AccountError` |
| `AccountStore.swift` | `@MainActor ObservableObject`; Keychain-backed; fail-open refresh |
| `AppleSignIn.swift` | nonce, request configuration, credential extraction |
| `WebOAuthSignIn.swift` | the Google sheet + the PKCE verifier |
| `SignInView.swift` / `AccountView.swift` | the two pages behind Settings → Account |

New on the server (`~/CommSight/website`): `/api/auth/native/{signup,login,apple,me,logout,account}`
plus `/api/auth/native/oauth/exchange`, and `lib/auth/{native,apple-native,native-handoff}.ts`.

Two things worth knowing about how it is built:

- **The session token is never put in a URL.** The obvious Google handoff redirects to
  `obelisk://auth/callback?token=…`, and Caddy logs query strings — that would write a live 30-day
  credential into a log file on the box. The callback carries a one-time code bound to a PKCE
  challenge instead; the verifier only ever travels in one TLS POST body.
- **Only a definite `401` signs anyone out.** A timeout or a captive portal leaves the pilot signed
  in on the last cached snapshot. Same fail-open rule as `EntitlementCurrency` — the alternative is
  signing a pilot out of their own app mid-flight.
- **And a `401` never brings the sign-in screen back** (added with the required account). It ends
  the session, and Settings then says to sign in again. Whether the sign-in screen is up at launch
  is read from a separate, local record that the device has registered (`RegistrationLatch`),
  which nothing the network says can clear. Only the pilot's own Sign out or Delete account does.
  That includes a `401` in answer to Delete account itself. The app used to take that as "already
  deleted". It now ends the session like any other `401`, keeps the device registered, says "Sign
  in again to delete your account." and reports the deletion as not done, because a dead session
  says nothing about whether the account still exists and is still billing.
- **Sign out and Delete account are refused while the aircraft is moving** (added with the
  required account), and the page says so. Each brings the sign-in screen back at the next
  launch, and the next launch can be in the air. "Moving" keeps the last speed GPS gave until a
  newer one replaces it, so the page adds: "If the aircraft is parked, close and reopen Obelisk."

**Account deletion is in-app** (Settings → Account → Delete account). That is an App Store
requirement and not optional: an app that can create an account must be able to delete it without
sending the pilot to a web form. (This sentence used to give a guideline subsection number, from
memory. Read the live text instead; `APP_STORE_LISTING.md` §5.) The server cancels Stripe billing
*before* deleting the row, so a cancellation failure can never orphan a live subscription.

### The icon

`AppIcon` and `BrandMark` now carry the **obelisk mark from the website's favicon**
(`public/brand/obelisk-black.svg`), white on black, replacing the CommSight antenna-and-arrow art.
Both are written from one source by `Tools/make_icon.py`, which was rewritten for it — they must
not drift, because `BrandMark` is the mark beside the wordmark in the top bar, the What's-new sheet
and onboarding.

Two things in that script are deliberate: the mark is lifted out as a coverage mask and white is
painted through it (inverting the bitmap instead leaves grey fringing on every anti-aliased edge),
and it is framed by **centroid rather than bounding box** — the stepped base carries more ink than
the shaft, so a bbox-centred obelisk sits visibly low, by 3.6% of its own height here.

Note the website's own `public/brand/app-icon.png` is still the OLD CommSight art, and it is what
the site serves as its `og:image` and Twitter card. Worth re-cutting from the same mark.

### Acknowledgements page

**Settings → General → About → Acknowledgements** is new, and one line on it is a compliance item
rather than a courtesy: *"NASA does not endorse Obelisk or any commercial product or service."*
The app uses NASA EONET and NASA POWER in a product that is sold, and NASA's media guidelines
require that its data not be used in a way implying endorsement. The website footer already
carried that sentence; the app did not.

The page also gathers the runtime data sources (FAA, NOAA, airplanes.live, RainViewer) and the
open-source notices for what is actually linked into the binary — MapLibre Native, llama.cpp,
WhisperKit and the D-DIN type family — plus the Privacy Policy and Terms links, which is where a
reviewer looks for them.

Per-layer attributions stay where they are: right under the thing they describe, which is the
correct place in flight.

> Not addressed, because it is a legal question rather than an engineering one: `charts/README.md`
> records that the chart collar clip shapes come from `jlmcgraw/aviationCharts` under **GPL-3.0**.
> They are a build-time `gdalwarp` cutline on public-domain FAA rasters and are not shipped in the
> app, but whether the resulting tiles are a derivative work is worth a real answer before selling.

### The rename

440 occurrences reviewed, **176 renamed** across 62 files; 264 deliberately left. The rule:

> **Rename everything a human reads. Change nothing a machine matches on.**

So these were **deliberately left alone**, and each one breaks something real if "finished" later:

| Left as-is | Why |
|---|---|
| `com.flycommsight.atctranscribe` and the `.tests`/`.uitests`/`.probe` ids | your decision — keeps the existing App Store Connect record, TestFlight testers and build history. Users never see a bundle id. |
| `KeychainBox` services `com.flycommsight.{install,notamapi,…}` | renaming orphans the stored NOTAM key and the install identity (the grandfathering signal) |
| `huggingface.co/…/commsight-nav`, `commsight-lz` | live dataset URLs; renaming is a 404 for every user |
| `commsight-cockpit-audio`, `commsight_source` | wire protocol with the Stratux/Obelisk appliance |
| `com.commsight.fpl` | declared UTI; changing it breaks the "Open in…" file association |
| `CloudKitTransport.zoneName = "CommSight"` | CloudKit **schema**. Changing it orphans every synced record. Now carries a comment saying so. |
| `COMMSIGHT_TRANSCRIPTION` / `COMMSIGHT_CLOUDSYNC` | compile conditions, invisible to users, and the transcription flag is one leg of a three-part atomic invariant. Zero benefit, non-zero risk. |
| Target/scheme `ATCTranscribe` | internal; renaming breaks every script in `Tools/`, the xcarchive naming and the test target names |

A blanket find-and-replace would have broken five things, so each was caught and reverted:
the appliance's Python package `commsight_cockpit_audio`, its install prefix `/opt/commsight`
(both set by scripts the sweep never touched, so renaming them in prose alone would hand you
commands that fail), the memory-note name `commsight-ux-decisions`, and — the one that matters
most — the **App Store Connect SKU `commsight-ios`**, which is fixed at app creation and can
never be changed. `RECOVERY.md` now says so next to it.

One naming collision is now live and worth knowing about: the **app** is Obelisk and the **cockpit
appliance** is also Obelisk, so `AppModel.swift:4807` reads "Set a valid Obelisk address in Settings
› Obelisk." It is dev-only surface (the hardware link is not sold), but reword it if it ever ships.

### Privacy manifest

`ATCTranscribe/PrivacyInfo.xcprivacy` — required since May 2024; without it the upload is accepted
and then bounced by email (ITMS-91053). Every entry was found by auditing the source:

- **Required-reason APIs:** UserDefaults `CA92.1` · file timestamps `C617.1` · disk space `E174.1` ·
  system boot time `35F9.1` (`CACurrentMediaTime()` in the wind renderer and the haptics debounce
  sits in this category even though neither has anything to do with the boot clock).
- **Collected:** email, name, user id (account only, linked) and **precise location** (not linked).

> The location entry is a judgment call and you should know why it is there. When the online traffic
> layer is on, `ADSBService` asks `api.airplanes.live` for traffic around a point, and that point is
> ownship's present position. It is a third-party request, so it is declared. It is marked *not
> linked* because that request carries no account, no device id and no cookie — it is an
> unauthenticated GET. Nothing else sends position anywhere.

**The App Privacy answers in App Store Connect must match this file** — Apple compares them.

---

## 2. Blockers — clear these before you submit

### 2.1 Bundled nav data — refreshed to cycle 2611 ✅

Done in this pass. The bundle was cycle 2610 (expired 2026-10-29) and a clean install opened on a
red "4 datasets have expired" banner — the exact failure `RELEASING.md` §1 was written about.
Everything now carries **cycle 2611, effective 2026-10-29, expires 2026-11-26**: the cycle IN
FORCE, never the next one (§2 of that file explains why a future cycle is the more dangerous
mistake — it is served as current with nothing on screen to notice).

`cifp.sqlite`, `apt.sqlite` and `procedures.json` did not need rebuilding: cycle 2611 had already
been built into `~/CommSight/navbuild/2611` on 2026-10-20 for the staging pipeline, with correct
provenance. They were verified and copied in. `airspace.json` and `plate_georef.json` were built
fresh.

Counts compared against the outgoing files, because a builder that fetches a bad source and writes
a valid, nearly-empty database is a failure that has actually happened here:

| Dataset | 2610 → 2611 |
|---|---|
| `apt.sqlite` | airports 19,427 → **19,434** · runways 23,191 → **23,195** · frequencies 40,480 → **40,634** |
| `cifp.sqlite` | procedures 52,352 → **52,317** · legs 201,030 → **200,853** · airways 19,391 → **19,392** · ILS 1,279 → **1,278** |
| `procedures.json` | airports 3,197 → **3,198** · plate rows 24,069 → **24,181** |
| `airspace.json` | 2,830 → **2,833** (class B/C/D 1,286 unchanged; SUA 1,544 → 1,547) |
| `plate_georef.json` | 9,987 → **9,898** georeferenced |

All small churn in both directions — nothing collapsed.

Two notes on how it was rebuilt, for the next person:

- **`airspace.json` takes two passes, in order.** `build_airspace_db.py` writes class B/C/D and the
  cycle, then `build_sua.py` merges special-use airspace into that file. Running them the other way
  round aborts by design, and `build_airspace_db.py` needs `pyshp` (installed into
  `~/CommSight/plate-georef-venv`) plus the 259 MB NASR subscription zip. `nfdc.faa.gov` answers
  **503 to a HEAD request** while serving GET perfectly well, so a reachability probe lies.
- **The plate georef roll cost a 2.6 GB fetch** of 11,049 IAP PDFs (~7 min) and a ~10 min build.
  `PlateGeorefTests` passes: cycles equal, no orphan rows, coverage above its 85% floor. The
  `no-embedded-geo=1151` count is the documented ~10% the FAA does not publish as geospatial PDFs.
  The cache lives at `~/CommSight/plate-georef-out/plates_cache_2611`; with 2610 still beside it
  that is **5.2 GB of plate PDFs** outside the repo. Safe to delete the 2610 one — it is
  reproducible from `fetch_plates.py` and nothing reads it after its cycle has rolled.

Committing this costs roughly **30 MB of git history, permanently** — the databases are plain
binary in `.gitattributes`, not LFS. That is the known price `RELEASING.md` §1 sets against doing
this per release rather than per cycle.

**The refresh surfaced a latent test bug, now fixed.** `FlightBagTests.testCycleWindowOrdered`
asserts a d-TPP cycle is 28 days, and it measured the span with `Calendar.current` — the device
timezone — while both dates are 0901Z instants. Cycle 2611 runs 2026-10-29 to 2026-11-26 and US
DST ends on 2026-11-01, so in America/Denver those instants are 27 days 23 hours apart and the
assertion failed on perfectly correct data. The app code was never wrong: `daysUntilExpiry`
already counts in UTC and says why. The test now does the same. Left alone it would have fired
every autumn, and the natural reading of a red test here — "the nav data is bad" — is the
expensive one.

Verified afterwards: `BundledNavDataTests` and `PlateGeorefTests` green.

### 2.2 Sign In with Apple on the App ID ✅

Done. `ATCTranscribe/ATCTranscribe.entitlements` declares `com.apple.developer.applesignin`, and
the App ID `com.flycommsight.atctranscribe` already carries the matching capability — queried on
2026-10-30, it reports `['APPLE_ID_AUTH', 'IN_APP_PURCHASE']`.

Worth keeping the failure mode written down anyway: without that capability the Apple button fails
at runtime with error 1000, which reads like a network fault and is not one.

### 2.3 App Store Connect listing changes ⛔

- The record is **already named `Obelisk EFB`** — nothing to rename. The bare `Obelisk` was
  evidently taken, and the name is a free-text field in any case; the bundle id never changes.
- **Privacy Policy URL:** `https://obeliskaerospace.com/legal/privacy`
- Fill in **App Privacy** to match `PrivacyInfo.xcprivacy` (§1).
- **Select build 116** — uploaded 2026-11-08, `VALID`. (The version record still has **112**
  attached from an earlier pass, so this has to be changed, not just confirmed.)

  The trap `RELEASING.md` §4 warns about has now caught this project twice, so it is worth the
  space. Local archives stopped at `ATCTranscribe_109.xcarchive`, which suggests 110 — but App
  Store Connect already held **111**, uploaded 2026-10-29 from somewhere other than this box, so
  the right answer was 112. Asking ASC again before shipping 113 confirmed 112 was the highest,
  and again before shipping 114 confirmed 113 was. Ask every time; the local directory has never
  once been the authority on what Apple has already seen.
  ASC is the authority and rejects a number it has seen. Always ask it, never the local `build/`
  directory: `GET /v1/builds?filter[app]={id}&sort=-version`.

### 2.4 The website and the native auth API ✅ (live)

Verified against production on 2026-10-30. The site answers 200 on `/`, `/legal/privacy`,
`/legal/terms` and `/forgot-password`, and **all seven native auth routes are deployed and
behaving correctly** — each returns this code's own error strings, so these are the handlers from
this change and not a coincidence:

| Request | Response |
|---|---|
| `GET /api/auth/native/me` (no token) | `401 {"error":"Not signed in."}` |
| `POST /api/auth/native/login` `{}` | `401 {"error":"Incorrect email or password."}` |
| `POST /api/auth/native/signup` `{}` | `400 {"error":"Enter a valid email address."}` |
| `POST /api/auth/native/apple` `{}` | `400 {"error":"Missing identity token."}` |
| `POST /api/auth/native/oauth/exchange` | `401 {"error":"This sign-in link is invalid or has expired."}` |
| `DELETE /api/auth/native/account` (no token) | `401 {"error":"Not signed in."}` |
| `GET` on a POST-only route | `405` |

Sign-in in a build shipped today therefore works.

> An earlier revision of this file asserted the site was not deployed. That was an assumption
> drawn from `appStoreComingSoon: true` in `config/site.ts`, never checked, and wrong. The check
> is one `curl` and it is now written down above.

Optional server config: `APPLE_NATIVE_CLIENT_IDS` (defaults to `com.flycommsight.atctranscribe`, so
nothing to do unless the bundle id ever changes). Google sign-in needs `GOOGLE_CLIENT_ID` /
`GOOGLE_CLIENT_SECRET`; without them the app degrades gracefully to "that sign-in option isn't
available right now".

### 2.5 The App Store Connect agreement ✅ (cleared)

Cleared. On 2026-10-21 every API endpoint returned
`403 FORBIDDEN.REQUIRED_AGREEMENTS_MISSING_OR_EXPIRED`; on 2026-10-30 the same read-only check
returns **200** and lists the app. Nothing more to do.

Keeping the note because the failure recurs whenever Apple issues a new agreement: it is **not** a
credential problem and no key can clear it — only the Account Holder, in App Store Connect →
Business / Agreements. It blocks uploads, certificate minting and build-number queries alike.

Run the read-only JWT check in `RECOVERY.md` **before** spending ~15 minutes on an archive. Do not
regenerate the `.p8` in response to a 403: Apple will not re-issue it.

---

## 3. Decisions I made, in case you'd choose differently

- **No upgrade button, no price, and no "subscribe on the web" link anywhere in the app.**
  Guideline 3.1.1 forbids buttons, links or other calls to action pointing at a purchasing
  mechanism other than IAP, and that covers a politely-worded website link. `AccountView` reports
  subscription *status* and stops, which is what 3.1.3(b) permits for a multiplatform service. The
  upgrade path belongs here as a real StoreKit purchase when M3 lands. (Both numbers are from
  memory and unchecked. Read the live text; `APP_STORE_LISTING.md` §5.)
- **Accounts do not feed `EntitlementStore`.** It still grants everything (M1), deliberately. Wiring
  them now would mean a pilot's charts could go dark because a Stripe webhook was slow. The seam is
  documented at the top of `AccountStore`. **Still true with the account required:** requiring an
  account changed what the app shows at launch, and nothing about what an account unlocks.
- ~~**The sign-in page leads with "an account is optional."**~~ **REVERSED BY THE OWNER, 2026-12-31:
  an account is required.** This is the decision the heading invited someone to make differently,
  and it has been. The page now says that Obelisk needs an account, that the pilot's plan is held
  on it, that nothing is sold in this version and that every feature is unlocked.
  The original bullet gave two reasons, and both still need an answer:
  - *"Guideline 5.1.1(i) forbids forcing registration for features that do not need it."*
    ⚠️ That subsection number was written from memory and has never been checked, and a review of
    this change reported that the sign-in rule is not under it. **Read the live guideline text
    before submitting**, all of the section and not one clause, because more than one clause
    bears on a required email account (`APP_STORE_LISTING.md` §5). Decide with it open whether
    "the plan is held on the account" meets it in a build that sells nothing. This file does not
    know, and says so rather than citing a number.
  - *"An EFB that wants a login before it shows a sectional is the wrong product anyway."* That
    objection is why the requirement is built the way it is. A device that has registered is never
    asked again, whatever the network says. A device that has not is shown the sign-in screen, and
    that screen offers "Continue without signing in" when the app cannot reach the account server,
    cannot confirm the device is stopped, the aircraft is moving or was within the hour, or
    signing in did not go through. What it costs is in `HANDOFF_ACCOUNT_REQUIRED.md` §7: a pilot
    who does not want an account can get past it.
- **The privacy policy keeps its "this is a starting template, review with counsel" banner.**
  Removing it is a legal judgment that is yours, not mine. A reviewer will read that page.
  I updated its substance: it previously said "nothing is sent to us from the app", which this
  change made false.
  ⚠️ **That update was for the OPTIONAL account. Nobody has re-read the policy, the landing page
  or the sign-up page since the account became required**, and the site is not in this
  repository. Read them before submitting; the sign-in screen links the policy from the first
  screen a reviewer sees.
- **Night theme gets the black Apple button.** Apple ships three styles and none is red; a white
  rectangle in front of a pilot at altitude costs dark adaptation.

---

## 4. Not blocking, but worth a decision

- ⚠️ **The website is not in version control.** `~/CommSight/website` has a `.git` directory but
  **zero commits and no remote** — all 212 files are untracked. That includes the entire account
  backend this pass added, so the server half of sign-in exists on one disk and nowhere else, with
  no history and no backup. Its `.gitignore` already covers `.env*.local`, so an initial commit
  would not leak the Stripe or SMTP secrets. Worth doing before the first deploy.
- **No `LICENSE` file** on a public repo, and `charts/README.md` notes the chart clip geometry is
  GPL-3.0 (`jlmcgraw/aviationCharts`, geometry only). Worth settling deliberately before selling.
- **No CI.** 2,185 unit + 64 UI tests, all run by hand on one box. `HANDOFF_MONETIZATION.md` §12
  calls this the largest execution risk in the programme, and that was before a paywall.
- **`plate_index.json` is cycle 2607**, four cycles behind, and it carries no dates so the currency
  sweep cannot see it. Harmless in this build — it only primes the Whisper decode, and
  transcription is compiled out — but it would matter the day that gate flips. It is rebuilt from
  the OCR corpus, not a cycle download, which is why `RELEASING.md` does not list it.
- **Docs are stale** beyond the rename: root `README.md` says build 41 and 438 tests (reality: 110
  and ~2,185); `ARCHITECTURE.md` says ~33k LOC against ~70k actual.
- **Forgot-password opens the website**, whose navigation includes a pricing page. Routinely
  accepted and standard for any app with web accounts, but it is the one external link in the
  account flow. **With the account required, that link is on the first screen a reviewer sees**,
  not three taps into Settings. Worth looking at the page it lands on before submitting.
- **~~UI suite not re-run in this pass.~~** It has been, twice: 68 executed, 12 skipped, 0 failures
  on an idle machine. See §1 for why a loaded one lies.

---

## 5. Trying the account flow before you ship

Against a local server — a DEBUG-only launch argument, because a release build that could be
pointed at an arbitrary host by a configuration profile is a credential-harvesting primitive:

```bash
xcrun simctl launch --console booted com.flycommsight.atctranscribe --account-host http://localhost:3000
```

Worth walking once each: create an account with email, sign out, sign back in, Sign in with Apple
(on a device — the simulator's Apple ID support is limited), and **delete the account**, then check
the `users` row is gone and any Stripe subscription is cancelled.

**With the account required, this walk is no longer enough by itself.** Sign out and Delete account
now bring the sign-in screen back at the next launch, and whether that screen offers "Continue
without signing in" depends on the connection and on what the device's position can prove, and a
simulator's network and simulated position stand in for neither. The pass that covers it is in
`HANDOFF_ACCOUNT_REQUIRED.md` §5 and §6, on a signed device, and `RELEASING.md` §3 makes it part of
every submission.

One trap when trying it in the simulator: an unsigned build's Keychain answers `-34018` to
everything, and the app reads "the Keychain did not answer" as a reason to open, never to ask. So
`Tools/preview.sh` (which launches the unsigned build that `Tools/setup.sh --build` makes) and
every script that builds with `CODE_SIGNING_ALLOWED=NO` will not show the sign-in screen by
themselves. A Debug build takes `--account-gate closed` to put it up; `preview.sh` passes
`--account-gate open`, and changing that word is how to preview the screen there.
