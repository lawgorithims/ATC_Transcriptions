# Obelisk — App Store Connect submission pack

Paste-ready metadata for the 1.0 listing. Pairs with `APP_STORE_SUBMISSION.md`, which covers the
build and what still blocks it; this file is only what goes in the App Store Connect form.

Every character count below was measured against Apple's limit, not estimated.

> ⚠️ **2026-12-31: an Obelisk account is now required.** This pack was written when the account was
> optional, and the reviewer was told so. Four places were rewritten for the requirement and have
> to be pasted into App Store Connect again before the first build that carries it is submitted:
> the description (§2), the review notes and Sign-In Information (§5), and the demo-account step
> (§8). §4's answers do not change, only the reason given for them. What the app does, and what it
> deliberately does not do, is in `HANDOFF_ACCOUNT_REQUIRED.md`.
>
> Three things this file cannot do for you, each explained where it comes up: read the live
> guideline text (§5), bring the Location purpose string into line with the review notes (§5), and
> re-read the website's privacy policy and landing copy, which were written for an optional
> account (§8).

---

## 0. The rename — already done, correctly

**Checked against App Store Connect on 2026-10-30: the record is already named `Obelisk EFB`,
still on bundle id `com.flycommsight.atctranscribe` (app id 6784833874).** So the rename landed the
right way — the existing record was renamed, not replaced. Nothing further to do here.

The bare name `Obelisk` was evidently unavailable, which §1 anticipated; `Obelisk EFB` was the
first fallback.

> One consequence worth knowing: the **store listing** reads `Obelisk EFB` while the **home-screen
> name** (`CFBundleDisplayName`) is just `Obelisk`. That is normal and usually desirable — the
> store name carries the search term, the icon caption stays short — but they are two different
> fields and they will not track each other automatically.

The reasoning is kept below, because it is the thing to re-read if anyone proposes a new record
later.

**It does not need a new app record, and creating one would cost real things.**

The App Store **name** is an editable text field. What is permanent is the **bundle ID**, and
`com.flycommsight.atctranscribe` is unchanged in this build precisely so the existing record keeps
working. Two app records cannot share a bundle ID, so "make a new app called Obelisk" really means
"abandon the old record and mint a new bundle ID", which costs:

- every TestFlight tester, re-invited from scratch;
- the build history (you would restart at build 1, and the old record's numbers stay burned);
- the App ID, its provisioning, and the Sign in with Apple capability, all set up again;
- the SKU `commsight-ios`, which is fixed at creation either way.

**Rename the existing record instead:** App Store Connect → the app → **App Information** →
*Localizable Information* → **Name**. Change `CommSight` to `Obelisk`, and set **Subtitle** while
you are there. The app has never been publicly released (TestFlight only), so this edit is
straightforward; for a live app the new name would ship with the next approved version.

Three things that do **not** change, and that nobody sees:

| Field | Value | Why it stays |
|---|---|---|
| Bundle ID | `com.flycommsight.atctranscribe` | immutable on an existing record |
| SKU | `commsight-ios` | fixed at app creation, permanently |
| Apple ID (numeric) | unchanged | Apple's own key for the record |

⚠️ **"Obelisk" may already be taken.** App Store names are globally unique. If Apple rejects it,
the fallbacks in §1 are ready. Check availability *before* you plan the launch around the bare
name.

---

## 1. Name, subtitle, keywords

| Field | Value | Count |
|---|---|---|
| **Name** | `Obelisk EFB` — **in use** | 11 / 30 |
| ↳ was preferred | `Obelisk` (apparently unavailable) | 7 / 30 |
| ↳ other fallback | `Obelisk Flight Bag` | 18 / 30 |
| **Subtitle** | `Offline electronic flight bag` | 29 / 30 |
| ↳ alternative | `Charts, plates & planning` | 25 / 30 |

**Keywords** (94 / 100) — comma-separated, no spaces, and deliberately free of words already in the
name or subtitle, since Apple indexes those anyway and repeating them wastes the budget:

```
aviation,sectional,VFR,IFR,approach,plate,METAR,TAF,ADS-B,pilot,chart,airport,glide,TFR,navlog
```

Note the name is now `Obelisk EFB`, so **EFB** is already indexed — do not spend keyword budget on
it. "electronic flight bag" is likewise covered by the subtitle.

**Promotional text** (142 / 170) — editable any time without review, so this is the field to use
for cycle news:

```
Cycle 2611 is aboard. Offline FAA charts, coded approaches, georeferenced plates and engine-out glide planning — built to work with no signal.
```

---

## 2. Description

Under the 4,000-character limit. Written from what the build actually does — nothing here describes
a feature that is compiled out.

**The second paragraph is the replacement for "There is no account to create before you can fly",**
which was true of 1.0 and is false from the build that requires an account. It gives the one reason
there is: the pilot's plan is held on the account. It gives no other, because no other has been
confirmed as true of this build. Its last sentence says what the sign-in screen does in an
aircraft, in a shorter form of what the review notes say (§5); when one changes, check the other. It does not say the
app "opens without asking" with no connection, because that is not what happens: the sign-in
screen appears, and the pilot taps Continue. The three cases it names are the ones a pilot will
recognise, not the whole list: the button is also offered for an hour after the aircraft was last
moving and when signing in does not go through. The review notes give all of it, and
`HANDOFF_ACCOUNT_REQUIRED.md` §1 is the exact statement.

```
Obelisk is an electronic flight bag that works with no signal.

Charts, procedures, plates and planning all run on your device. Nothing about your flying leaves
the iPad, and the moving map keeps working when the cell service does not.

Obelisk needs an Obelisk account, because your plan is held on it. Nothing is sold in this version,
and every feature is unlocked. You sign in once on each device. After that Obelisk does not ask
again, with or without a connection, unless you sign out or delete the account yourself. Obelisk is
used in flight, so on a device that has not signed in yet the sign-in screen offers "Continue
without signing in" whenever it cannot reach the account server, cannot confirm that the device is
stopped, or the aircraft is moving.

OFFLINE CHARTS
• FAA VFR sectionals and IFR low and high enroute charts, full CONUS
• Download by route or by area, then fly them with no connection
• Cockpit, Day and Night themes — Night emits red only, to protect dark adaptation

PROCEDURES AND PLATES
• Coded approaches, SIDs and STARs drawn on the map, with holds and a vertical profile
• Around 9,900 georeferenced approach plates: your aircraft on the plate, and the plate as a
  map layer
• Terminal procedure charts for more than 3,100 airports

AIRPORTS
• A nationwide directory — over 19,000 airports, runway geometry and 40,000+ frequencies
• Field elevation, runway dimensions, and the frequencies you actually need on the ramp

WEATHER AND HAZARDS
• METAR, TAF and a 7-day outlook, with flight category at a glance
• Radar, animated winds aloft, and density altitude
• Temporary Flight Restrictions and natural-hazard events on the map

WHEN THE ENGINE QUITS
• Nearest-airport ranking by what you can actually glide to, not just what is closest
• Glide footprint on the map, height above ground, and a departure turnback briefing built
  around a number you set yourself from practice — Obelisk never invents one for you

FLIGHT PLANNING
• Type a route in plain language and see it on the chart
• Import and export Garmin .fpl, including straight from ForeFlight's share sheet
• A logbook and a hand-written note library that travel with you

TRAFFIC
• Live ADS-B traffic over the internet, or from a Stratux receiver on the aircraft's own Wi-Fi

NAVIGATION DATA THAT TELLS YOU THE TRUTH
Obelisk ships with a current FAA cycle and updates procedures, airports and the plate index over
the air. When a dataset goes out of cycle it says so, in a banner you cannot miss. Expired data
that looks authoritative is the failure this app is built to avoid, so currency is never behind a
paywall.

IMPORTANT
Obelisk is an aid to situational awareness. It is not certified for navigation and does not replace
official charts, an official weather briefing, or the pilot in command's judgement. Always verify
against current official sources.

Requires iOS 17 or later. iPhone and iPad.
```

---

## 3. URLs, category, rating

| Field | Value |
|---|---|
| **Privacy Policy URL** | `https://obeliskaerospace.com/legal/privacy` |
| **Support URL** | `https://obeliskaerospace.com` |
| **Marketing URL** | `https://obeliskaerospace.com` |
| **Copyright** | `2026 Obelisk Aerospace LLC` |
| **Primary category** | Navigation |
| **Secondary category** | Weather |
| **Age rating** | 4+ — no objectionable content; answer "None" to every questionnaire item |
| **Pricing** | Free (no in-app purchases in this build — see §5) |

✅ The privacy policy URL resolves — `https://obeliskaerospace.com/legal/privacy` returns 200,
checked 2026-10-30. A reviewer will be able to open it.

---

## 4. App Privacy answers

These must agree with `ATCTranscribe/PrivacyInfo.xcprivacy` — Apple compares them, and a mismatch
is a rejection. Audited against the shipping code on 2026-11-11; what was checked is at the end.

### The click path in App Store Connect

**App Store Connect → Obelisk EFB → App Privacy → Get Started.**

1. **"Do you or your third-party partners collect data from this app?" → Yes.**
2. Tick exactly these four data types and nothing else:
   - Contact Info → **Email Address**
   - Contact Info → **Name**
   - Identifiers → **User ID**
   - Location → **Precise Location**
3. Then answer three questions for each. ASC asks them per data type, not once:

| Data type | Used for | Linked to identity | Used for tracking |
|---|---|---|---|
| Email Address | App Functionality | **Yes** | No |
| Name | App Functionality | **Yes** | No |
| User ID | App Functionality | **Yes** | No |
| Precise Location | App Functionality | **No** | No |

4. Leave the tracking-domains list **empty**, and answer **No** to tracking across apps and
   websites. The app has no advertising identifier, no analytics SDK and no tracking of any kind.
5. **Publish.** ⚠️ The answers do not go live until you press Publish, and a version cannot be
   submitted while they are incomplete — this is the hard gate before submission.

### Why each answer is what it is

- **Email, name and user id are collected when the pilot signs in or creates an account.** From the
  build that requires an account, the app asks every pilot to do that, because their plan is held
  on the account. So expect nearly every install to send the three, where under the optional
  account most never did. **The answers above do not change**: the same three data types, linked,
  App Functionality, no tracking. Linked by definition — recognising the pilot next time is the
  point. A pilot who taps "Continue without signing in" (offered when the app cannot reach the
  account server, cannot confirm the device is stopped, the aircraft is moving or was within the
  hour, or signing in did not go through) sends none of them.
  ⚠️ **This bullet used to say that an app that is never signed into makes no request to our
  servers at all. Do not repeat that to a reviewer; it stopped being true before the account became
  required.** The daily update check (`AppUpdateChecker`) and now the sign-in screen's check that
  the account server is answering (`AccountAPI.hostAnswers`) both send
  `GET https://obeliskaerospace.com/api/version`. Neither sends a token, an account, a device id or
  a position (each says so in its own comment), so neither adds anything to the answers above.
- **Precise location is collected but NOT linked.** With the online traffic layer switched on, the
  app asks `api.adsb.lol` for traffic around a point, and that point is ownship's position:
  `https://api.adsb.lol/v2/point/{lat}/{lon}/{radius}`. A third-party request, so it is declared.
  Unlinked because it is an unauthenticated GET carrying no account, no device id and no cookie,
  so neither we nor they can tie it to a person.
  ⚠️ **The host changed.** This said `api.airplanes.live` until that provider started refusing
  the app's requests. Same answer, different host — but if a reviewer asks, name the right one.

### "Collect" has a narrow definition, and location sits near its edge

Apple's wording on the first screen: *transmitting data off the device in a way that allows you
and/or your third-party partners to access it **for a period longer than necessary to service the
transmitted request in real time***. Partners are defined as vendors *whose code you have added to
the app*.

Read strictly, the ADS-B position arguably falls OUTSIDE that: it is an unauthenticated GET whose
answer comes back immediately, nothing is retained by us, it never touches our servers, and
adsb.lol's code is not in the app — it is an HTTP endpoint we call, not an embedded SDK.

**Declare it anyway.** Three reasons, in order:
1. `PrivacyInfo.xcprivacy` declares `NSPrivacyCollectedDataTypePreciseLocation`, and **Apple
   compares the manifest against these answers**. Saying "not collected" here while the manifest
   says otherwise is a mismatch, which is a rejection — and the mismatch is the risk, whichever of
   the two is "more correct" in the abstract.
2. **We cannot verify what adsb.lol retains.** The carve-out turns on the recipient not keeping the
   data, and that is their log policy, not ours to assert.
3. It costs almost nothing. It shows on the product page as *Location — not linked to you*, which
   is both accurate and unremarkable.

⚠️ If anyone later decides to drop it, **change the manifest in the same edit**, and write down
what made adsb.lol's retention knowable. Changing one of the two alone is the failure mode.

The ACCOUNT data decides the first question regardless: email, name and user id are sent to our own
servers and kept there, so "Yes, we collect data from this app" is unambiguous even if location
were removed.

### Everything else is NOT collected, and this was checked rather than assumed

- **No analytics or crash SDK.** No Firebase, Crashlytics, Sentry, Amplitude, Mixpanel, Segment,
  AppsFlyer, Adjust, Bugsnag or Datadog anywhere in the target.
- **Crash Data and Performance Data → do NOT tick them**, even though the app shows MetricKit data.
  `BatteryDiagnosticsView` displays the latest MetricKit daily payload — crash and energy
  diagnostics — in an opt-in screen with a Copy button. The app NEVER TRANSMITS IT: the user copies
  it and sends it themselves. Apple's test is *transmitting data off the device in a way that allows
  you to access it*, and a clipboard copy the pilot chooses to make is the user acting, not the app
  collecting. The only endpoints the app posts to are the seven `/api/auth/native/*` routes; there
  is no diagnostics endpoint. Apple's own TestFlight and Xcode crash reporting is Apple's
  collection, not ours, and is never declared here.
  ⚠️ This flips the day anything POSTs that payload automatically. If a "send diagnostics" button
  is ever wired to a server, Crash Data and Performance Data become required.
- **The install id never leaves the device.** `InstallIdentity` writes to the Keychain and is read
  locally; no request carries it.
- **Nothing else sends position.** Every other network call is either a nationwide feed with no
  coordinates in it (`aviationweather.gov` airsigmet/cwa, `api.weather.gov` alerts, `tfr.faa.gov`)
  or is keyed to an AIRPORT's published coordinate rather than the pilot's — `power.larc.nasa.gov`
  takes a lat/lon, and it is the airport's, from `PowerClimateStore.stats(ident:coord:)`.
- **No audio.** Transcription is compiled out of this build (`Core/Features.swift`), so nothing is
  captured. If that gate is ever flipped, this section and the manifest both change.
- **No CloudKit in build 116.** Logbook and notes sync is behind `COMMSIGHT_CLOUDSYNC`, which is
  commented out in `project.yml` and ships without the entitlement, so no `CKContainer` is ever
  instantiated. If it is enabled later it writes to the pilot's OWN private database, which Apple
  does not treat as developer-collected — but re-read this section in the same change.
- **No purchases.** Billing is deferred and lives on the website; the app processes no payment.
- **Charts, plates, procedures, routes, the logbook and notes never leave the device.**

---

## 5. App Review notes

Paste into **App Review Information → Notes**. Written to pre-empt the questions this app will
actually draw. The first of them is now the sign-in screen, so that comes straight after what the
app is.

⚠️ **These notes replace the 1.0 notes, which said "SIGNING IN IS OPTIONAL — PLEASE TRY IT BOTH
WAYS".** Submitting a build that requires an account with the old notes still in App Store Connect
tells the reviewer the opposite of what the binary does.

```
WHAT THIS APP IS
Obelisk is an electronic flight bag for general-aviation pilots. Charts, instrument procedures,
approach plates, airport data and flight planning run on the device and work with no network
connection.

AN OBELISK ACCOUNT IS REQUIRED
Obelisk asks every pilot to sign in or create an Obelisk account, because the pilot's plan is held
on that account. Nothing is sold in this build, and every feature is unlocked for every account.

A device that has not signed in opens on the sign-in screen. Sign-up is open on that screen: Sign
in with Apple, or email and password, creates an account immediately with no invite code and no
email verification step. A demo account is in Sign-In Information.

Once a device has signed in, the sign-in screen does not come back, even with no connection or
after the session has ended. It returns only after the pilot's own Sign out or Delete account, and
then the next time the app opens.

WHY THE SIGN-IN SCREEN CAN OFFER "CONTINUE WITHOUT SIGNING IN"
Obelisk is used in flight, often with no connection, and a pilot must not be locked out of the
charts in the air. So the sign-in screen offers "Continue without signing in" when the app cannot
reach the account server, when it cannot confirm that the device is stopped, when the aircraft is
moving or has moved in the last hour, or when signing in does not go through (an attempt the
server did not answer, or three attempts refused). At 30 knots or more the screen takes itself
away. A pilot who continues is asked again the next time the app opens, and can sign in at any
time at Settings (the gear on the Map tab) -> Account.

You may see that button during review. A device indoors, or one with no GPS, often cannot confirm
that it is stopped, and the button then appears after a short wait. On a device that has a
connection and a GPS position showing that it is stopped, the button does not appear and signing
in is needed to continue.

ACCOUNT DELETION
Account deletion is in the app at Settings (the gear on the Map tab) -> Account -> Delete account,
and it cancels any billing before it removes the record. Afterwards the app keeps running, and the
sign-in screen returns the next time it opens. Sign out and Delete account are unavailable while
the device is moving, and the page says so. If you test deletion, please use a separate account so
that the demo account stays available: sign out at Settings -> Account, and create one on the form
shown there.

NO PURCHASES IN THIS BUILD
There is no in-app purchase, no paywall, no price shown anywhere, and no link to any external
purchase mechanism. Every feature is available to every user.

DATA SOURCES AND ATTRIBUTION
Aeronautical data is United States FAA public-domain data (CIFP, NASR, d-TPP, TFRs). Weather is
NOAA/NWS. Hazard and climate layers use NASA EONET and NASA POWER; NASA does not endorse Obelisk.
Live traffic is from adsb.lol. Each source is attributed in the app where it is displayed.

SAFETY POSITIONING
Obelisk is an aid to situational awareness and is not certified for navigation. The app states
this, and it warns the pilot with an unmissable banner whenever any bundled dataset falls out of
its FAA cycle rather than presenting stale data as current.

LOCATION
Location is used to show the aircraft's position on the chart, to compute glide range, and to tell
whether the device is stopped before the app insists on signing in, all on-device. It is sent off
the device only when the optional online traffic layer is enabled, to request traffic near that
point, with no identifier attached.
```

### ⚠️ The LOCATION paragraph now says more than the purpose string does

The notes above tell Apple that Location is also used "to tell whether the device is stopped before
the app insists on signing in". That is true of the binary. **The purpose string iOS shows with the
Location question does not say it.** `NSLocationWhenInUseUsageDescription` in `ios/project.yml`
still reads: "Obelisk shows your aircraft's position on the chart map using your device's GPS."

So the review notes describe a use that the purpose string leaves out, and a reviewer can hold the
two side by side: on a first launch the Location question comes up over the sign-in screen itself.
**Update the string in `project.yml` before the build is archived** (it is compiled in), so that it names both uses in plain
words, for example: "Obelisk shows your aircraft's position on the chart map using your device's
GPS, and uses it on this device to tell whether the aircraft is stopped." The wording is the
owner's. The change that made the account required did not edit `project.yml`, on purpose, so this
is still to do. One test reads that key (`TranscriptionGateTests`), and it only objects to a
string that mentions transcribing. Apple's guidelines have a sentence about what purpose strings
must cover; read it on the live page with the rest (below) and do not take its number from here.

### Sign-In Information: tick "Sign-in required", and supply a demo account

App Store Connect's **App Review Information → Sign-In Information** has a *"Sign-in required"*
checkbox. **Tick it, and fill in a demo account's user name and password.** This reverses what this
section said for 1.0, when the account was optional, the box stayed off and no demo account
existed. From the build that requires an account, a reviewer on a stationary device with a
connection is stopped at the sign-in screen, and a reviewer stopped at a login with no credentials
is a rejection before any feature has been seen.

The demo account:

- **Create it on the live site as an ordinary email-and-password account, and type it straight
  into the two App Store Connect fields.**
  ⚠️ **NEVER write its address or its password in this repository, a commit message, an issue or a
  script. This repository is public.**
- **It needs no plan.** `EntitlementStore.resolve()` returns `.proPerformance` unconditionally in
  this build and does not read the account at all, by the decision recorded in §3 of
  `APP_STORE_SUBMISSION.md`. Any account sees every feature.
- **Sign in with it on a device running the build you are about to submit, before you submit.**
  That checks that the site is up and that the login route accepts the account. ⚠️ **It does not
  check `/api/version`.** If that route is broken the sign-in still succeeds; the only effect is
  that the sign-in screen offers Continue to everybody, and the requirement is silently off. So
  run the `curl` commands in `HANDOFF_ACCOUNT_REQUIRED.md` §5, step 0, as well. The two together
  are the check of the reviewer's path.
- **Check that it still exists before every submission and every resubmission.** In-app deletion
  works on it like on any other account, and the notes above point the reviewer at that path. They
  ask for a separate account to be used for it, made at Settings → Account after signing out
  (once a device has signed in, the opening sign-in screen is gone, so that is where the form
  is). Do not rely on the reviewer doing that.
- **Sign-up stays open on the sign-in screen** (`app/api/auth/native/signup/route.ts` — validate,
  insert, return a session; no invite code, no verification mail), so a reviewer can also make an
  account of their own. Keep it open for as long as an account is required: with sign-up closed,
  the demo account is the only way past a wall that Apple's reviewer is standing at.

**Forced registration is what a reviewer will look at first, so say why, and say only what is
true.** The one reason is that the pilot's plan is held on the account. Give no other: no other has
been confirmed as true of this build, in which nothing is sold and every feature is unlocked, and
a reason the binary does not bear out is worse than a short one that it does.

⚠️ **READ THE LIVE APP REVIEW GUIDELINES ON ACCOUNTS BEFORE YOU SUBMIT, AND READ THE WHOLE OF THE
DATA-COLLECTION SECTION, NOT ONE CLAUSE.** Earlier revisions of this file cited one subsection
number as forbidding forced registration for features that do not need it, and described the
optional account as designed around it. That number was written from memory and never checked
against Apple's own text, and the same is true of every subsection number in this file and in
`APP_STORE_SUBMISSION.md`. **Treat none of them as fact.** Subsections are renumbered and reworded,
and this file is not where to find out what they say today.

A review of this change on 2026-12-31 did open the live page, and reported two things that the
owner should confirm for themselves and not take from here:

- the rule about signing in was not under the subsection the older text cites, but under a
  different one, headed for account sign-in, which also carries the in-app deletion requirement.
  As reported, it turns on whether the app has significant account-based features;
- **more than one clause applies.** A second one, about apps asking for basic contact
  information such as a name and an email address, was reported as worded more directly against
  making that a condition of using the app. An owner who reads only the sign-in clause will not
  see the sentence a reviewer is most likely to quote.

Read the section through with both in mind, and anything else in it that touches an account, an
email address or a purpose string. The notes above tell the reviewer that nothing is sold and that
every feature is unlocked for every account, so the question a reviewer will ask is what the
account is for. The one true answer is that the pilot's plan is held on it. Whether that satisfies
the live wording, in a build that sells nothing, is the owner's judgment to make with the text
open. This file cannot settle it and does not try to. What it can do is make sure the reviewer is
told exactly what the binary does, which is what the notes above are for. What the build has going
for it is that "Continue without signing in" exists, and the notes say when.

In-app account deletion is required of an app that lets people create an account, which is why the
notes name the exact path: a reviewer who cannot *find* deletion is not helped by a demo account,
and is helped by a sentence.

**Why the notes name Apple and email but not Google.** Google sign-in needs `GOOGLE_CLIENT_ID` and
`GOOGLE_CLIENT_SECRET` on the server; without them the app degrades politely to "that sign-in
option isn't available right now". Promising a reviewer a button that answers that way is a worse
outcome than not mentioning it. Confirm those two are set in production and you can add Google
back to the paragraph. **This matters more than it did:** the Google button is now on the first
screen a reviewer sees, so check what it answers in production before submitting, whether or not
the notes mention it.

---

## 6. Screenshots

Apple requires one set per device class you support. The app is universal, so **both**:

| Device class | Accepted size | Simulator to use |
|---|---|---|
| iPhone 6.9" | 1320 × 2868 | iPhone 17 Pro Max |
| iPad 13" | 2064 × 2752 | iPad Pro 13-inch (M5) |

Up to 10 each; the first two or three are what most people actually see.

Suggested order, strongest first:
1. Moving map with a sectional and the route drawn
2. A georeferenced approach plate with ownship on it
3. Nearest-airport / engine-out glide ranking
4. Airport page — runways, frequencies, weather
5. Weather: radar or winds aloft
6. Night theme, to show the red-only cockpit mode

The repo already has a harness: `ATCTranscribeUITests/ScreenshotTests` with `Tools/screenshots.sh`,
which arranges the model-less demo build so the shots are deterministic. It was built for the
README, so the framing is close but not an App Store set — expect to curate.

```bash
SCREENSHOTS=1 bash ios/Tools/screenshots.sh
```

⚠️ Screenshots must show the app as it ships. Do not include the developer-only flight simulator,
the demo-flight view or the test bench — all three are behind the seven-tap unlock and publish a
fake GPS position.

---

## 7. Version and build

| Field | Value |
|---|---|
| Version | `1.0` |
| Build | **112** — App Store Connect already holds 111 (uploaded 2026-10-29). Ask ASC, never the local `build/` dir. |
| Minimum iOS | 17.0 |
| Devices | iPhone + iPad (universal) |
| Export compliance | already answered by `ITSAppUsesNonExemptEncryption = false` in the plist; ASC will not ask |

**What to put in "What's New in This Version":** for a first release Apple ignores it, but the app
has its own release-notes history in `UI/WhatsNew.swift` if you want to draw on it.

> ⚠️ **This table is the 1.0 submission and is stale.** 1.0 is live, and builds now ship on a later
> version (`RELEASING.md` §4). For the build that requires an account, the version, the build
> number and the "What's New in This Version" text are in `HANDOFF_ACCOUNT_REQUIRED.md` §8. The
> build number is not written there either, on purpose: it is read from App Store Connect.

---

## 8. Order of operations

1. ~~Rename the ASC record~~ — done, `Obelisk EFB`.
2. ~~Enable Sign In with Apple on the App ID~~ — done, `APPLE_ID_AUTH` present.
3. ~~Confirm the ASC agreements~~ — done, the API returns 200.
4. ~~Deploy the website~~ — done; the site and all seven native auth routes are live.
5. **Create the App Review demo account** — **needed again, from the build that requires an
   account.** It was struck out for 1.0, when no feature required a login and Sign-In Information
   stayed unchecked. Now the box is ticked and the account goes in the two fields beside it; see
   §5. Create it on the live site and never commit it.
6. Set the **Subtitle** in App Information if it is not set yet (§1).
7. **Update the Location purpose string** in `project.yml` so that it covers what the review notes
   say (§5). It is compiled into the build, so it comes before the archive.
8. Archive and upload the next build via `Tools/ship_testflight.sh` — **ask ASC for the build
   number first**, never the local `build/` directory.
9. **Re-read the live website before submitting, with the required account in mind.** The privacy
   policy at the Privacy Policy URL (§3), the landing page and the sign-up page were all written
   when the account was optional. Look for "optional", "no account needed", "nothing is sent
   unless you sign in" and anything like them. The website is not in this repository and nobody
   checked those pages for this change. The policy is linked from App Store Connect and from the
   sign-in screen, which is now the first screen a reviewer sees, so a page that says the account
   is optional is one tap from a screen that says it is required.
10. Fill in §1–§5 above, upload screenshots, submit.
