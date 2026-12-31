import XCTest
@testable import ATCTranscribe

/// The launch half of the account requirement: is the sign-in screen up when the app opens?
///
/// An account is required from this build, and the app is opened in flight. Those two facts only
/// fit together if the wall can never appear in front of a pilot whose device has already
/// registered, whatever the Keychain, a restore, a reinstall or the server did since. So the rule
/// is deliberately lopsided: the gate closes only when both stores positively say "not
/// registered", and everything unknown opens it. That is the opposite polarity to `Entitlements`,
/// which is why it is pinned here case by case. A change that "tidies" unknown into absent passes
/// every other test in the suite and walls registered pilots.
final class AccountGateTests: XCTestCase {

    private let answers: [RegistrationLatch.Answer] = [.registered, .released, .absent, .unknown]

    /// The table in `AccountGate.isClosedAtLaunch`'s doc-comment, written out a second time on
    /// purpose: (UserDefaults, Keychain, closed). Four rows close. If the policy changes, change
    /// the row here by hand and say why in the commit, do not regenerate it from the code.
    private let launchTable: [(RegistrationLatch.Answer, RegistrationLatch.Answer, Bool)] = [
        (.registered, .registered, false),
        (.registered, .released,   false),
        (.registered, .absent,     false),
        (.registered, .unknown,    false),

        (.released,   .registered, false),
        (.released,   .released,   true),
        (.released,   .absent,     true),
        (.released,   .unknown,    false),

        (.absent,     .registered, false),
        (.absent,     .released,   true),
        (.absent,     .absent,     true),
        (.absent,     .unknown,    false),

        (.unknown,    .registered, false),
        (.unknown,    .released,   false),
        (.unknown,    .absent,     false),
        (.unknown,    .unknown,    false),
    ]

    private func reading(_ defaults: RegistrationLatch.Answer,
                         _ keychain: RegistrationLatch.Answer) -> RegistrationLatch.Reading {
        RegistrationLatch.Reading(defaults: defaults, keychain: keychain)
    }

    // MARK: isClosedAtLaunch

    /// All sixteen combinations of what the two stores can say.
    func testTheGateClosesOnlyOnTwoPositiveNegatives() {
        for defaults in answers {
            for keychain in answers {
                let rows = launchTable.filter { $0.0 == defaults && $0.1 == keychain }
                XCTAssertEqual(rows.count, 1,
                               "the table needs exactly one row for \(defaults)/\(keychain)")
            }
        }
        XCTAssertEqual(launchTable.count, 16)

        for (defaults, keychain, closed) in launchTable {
            let wanted = closed ? "CLOSED" : "open"
            XCTAssertEqual(AccountGate.isClosedAtLaunch(reading(defaults, keychain)), closed,
                           "UserDefaults \(defaults) / Keychain \(keychain) must leave the gate "
                           + "\(wanted). The gate closes only when both stores positively say not "
                           + "registered (released or absent). Unknown is never a negative.")
        }
    }

    /// ⚠️ THE CASE THE OBVIOUS IMPLEMENTATION GETS WRONG.
    ///
    /// A Keychain that would not look (-25308 before first unlock, -34018 in an unsigned build)
    /// reads `unknown`. Folded into `absent`, a registered pilot who restarts the iPad and opens
    /// the app before unlocking it properly meets the sign-in screen. It must open, whatever the
    /// other store says.
    func testAStoreThatDidNotAnswerNeverClosesTheGate() {
        for other in answers {
            XCTAssertFalse(AccountGate.isClosedAtLaunch(reading(other, .unknown)),
                           "Keychain unknown with UserDefaults \(other) closed the gate")
            XCTAssertFalse(AccountGate.isClosedAtLaunch(reading(.unknown, other)),
                           "UserDefaults unknown with Keychain \(other) closed the gate")
        }
    }

    /// One store saying yes is enough, even next to a sign-out marker. A sign-out that died after
    /// writing one store must not leave a wall behind.
    func testEitherStoreSayingRegisteredOpensTheGate() {
        for other in answers {
            XCTAssertFalse(AccountGate.isClosedAtLaunch(reading(.registered, other)),
                           "UserDefaults registered with Keychain \(other) closed the gate")
            XCTAssertFalse(AccountGate.isClosedAtLaunch(reading(other, .registered)),
                           "Keychain registered with UserDefaults \(other) closed the gate")
        }
    }

    /// The two launches that ARE asked to sign in: a device nobody has registered, and one whose
    /// pilot signed out. If neither closes, the requirement does not exist.
    func testAFreshInstallAndASignedOutDeviceAreAsked() {
        XCTAssertTrue(AccountGate.isClosedAtLaunch(reading(.absent, .absent)), "a fresh install")
        XCTAssertTrue(AccountGate.isClosedAtLaunch(reading(.released, .released)), "after Sign out")
        XCTAssertTrue(AccountGate.isClosedAtLaunch(reading(.released, .absent)),
                      "signed out, then restored onto a new iPad")
        XCTAssertTrue(AccountGate.isClosedAtLaunch(reading(.absent, .released)),
                      "signed out, then deleted and reinstalled")
    }

    // MARK: shouldRegisterAtLaunch

    /// A session token on the device outranks a sign-out marker.
    ///
    /// Sign-out clears the credential first and writes `released` second, so a token next to a
    /// `released` means the pilot signed in again and the latch write did not land, or a sign-out
    /// died half-way. Either way a signed-in pilot must not be behind a wall.
    func testATokenOnTheDeviceRegistersWhateverElseIsRecorded() {
        for defaults in answers {
            for keychain in answers {
                for everSignedIn in [false, true] {
                    XCTAssertTrue(
                        AccountGate.shouldRegisterAtLaunch(reading(defaults, keychain),
                                                           hasEverSignedIn: everSignedIn,
                                                           tokenFound: true),
                        "a token was found but \(defaults)/\(keychain) was not registered")
                }
            }
        }
    }

    /// THE BACK-FILL for devices from 1.0 and 1.0.1, which signed in before the latch existed.
    ///
    /// Their stores are empty, and all they carry is `hasEverSignedIn`. Without this every
    /// existing account holder whose session the server has since ended meets the sign-in screen
    /// on the first launch of this build, which is exactly the wall the latch exists to prevent.
    func testADeviceThatHasSignedInBeforeIsBackFilled() {
        XCTAssertTrue(AccountGate.shouldRegisterAtLaunch(reading(.absent, .absent),
                                                         hasEverSignedIn: true, tokenFound: false))
        XCTAssertTrue(AccountGate.shouldRegisterAtLaunch(reading(.absent, .unknown),
                                                         hasEverSignedIn: true, tokenFound: false))
        XCTAssertTrue(AccountGate.shouldRegisterAtLaunch(reading(.unknown, .absent),
                                                         hasEverSignedIn: true, tokenFound: false))
    }

    /// ...unless the pilot's own sign-out is on record. `hasEverSignedIn` is never cleared, so
    /// without this clause Sign out could not bring the sign-in screen back, ever.
    func testASignOutOnRecordStopsTheBackFill() {
        let signedOut = [reading(.released, .released), reading(.released, .absent),
                         reading(.absent, .released), reading(.released, .unknown),
                         reading(.unknown, .released)]
        for stores in signedOut {
            XCTAssertFalse(
                AccountGate.shouldRegisterAtLaunch(stores, hasEverSignedIn: true, tokenFound: false),
                "\(stores.defaults)/\(stores.keychain): the pilot signed out, and the launch "
                + "back-fill registered the device again. Sign out would never ask for the account.")
        }
    }

    /// A device that has never signed in is not registered by the back-fill, whatever the stores
    /// failed to say. (Whether its gate closes is `isClosedAtLaunch`'s business: unknown opens it
    /// for this launch without writing anything.)
    func testADeviceThatNeverSignedInIsNotBackFilled() {
        for defaults in answers where defaults != .registered {
            for keychain in answers where keychain != .registered {
                XCTAssertFalse(
                    AccountGate.shouldRegisterAtLaunch(reading(defaults, keychain),
                                                       hasEverSignedIn: false, tokenFound: false),
                    "\(defaults)/\(keychain) with no sign-in on record and no token was registered")
            }
        }
    }

    /// The heal: one store says registered, so the other is written too. A restored iPad carries
    /// the UserDefaults copy and not the Keychain one, and a reinstall the reverse.
    func testAStoreThatAlreadySaysRegisteredHealsTheOther() {
        for other in answers {
            XCTAssertTrue(AccountGate.shouldRegisterAtLaunch(reading(.registered, other),
                                                             hasEverSignedIn: false, tokenFound: false),
                          "UserDefaults registered / Keychain \(other)")
            XCTAssertTrue(AccountGate.shouldRegisterAtLaunch(reading(other, .registered),
                                                             hasEverSignedIn: false, tokenFound: false),
                          "Keychain registered / UserDefaults \(other)")
        }
    }

    // MARK: Which sign-in failures hand the pilot the exit

    /// The pilot tried to sign in and the service did not meet them: they may continue without it.
    ///
    /// `.unauthorized` belongs here too. It is not an answer to a sign-in (a wrong password is a
    /// `.message`), so seeing it means something between the app and the server is not ours.
    func testAFailureTheServerDidNotAnswerHandsOverTheExit() {
        for error in [AccountError.offline, .badResponse, .unauthorized] {
            XCTAssertTrue(AccountGate.leavesSignInUnanswered(error),
                          "\(error) left the pilot at the sign-in screen with no way past it. With "
                          + "no connection or a broken server that is a lockout.")
        }
    }

    /// The server (or Apple) answered and the way in is still open: the wall stands. If a wrong
    /// password handed over the exit, typing one would be the way around the requirement.
    func testAnAnswerFromTheServerKeepsTheWall() {
        XCTAssertFalse(AccountGate.leavesSignInUnanswered(.message("Incorrect email or password.")))
        XCTAssertFalse(AccountGate.leavesSignInUnanswered(.cancelled),
                       "backing out of the Apple sheet is not a failure of the service")
    }

    // MARK: Debug launch arguments

    #if DEBUG
    private let underXCTest = ["XCTestConfigurationFilePath": "/tmp/session.xctestconfiguration"]

    /// `--account-gate closed|open` decides, and outranks both automatic openings. The gate's own
    /// UI tests pass `-atc.onboardingDismissed` as well, so if the token won, they could never
    /// meet the screen they exist to test.
    func testTheExplicitFlagDecides() {
        XCTAssertEqual(AccountGate.debugClosedOverride(arguments: ["Obelisk", "--account-gate", "closed"],
                                                       environment: [:]), true)
        XCTAssertEqual(AccountGate.debugClosedOverride(arguments: ["Obelisk", "--account-gate", "open"],
                                                       environment: [:]), false)
        XCTAssertEqual(AccountGate.debugClosedOverride(arguments: ["Obelisk", "--account-gate", "CLOSED"],
                                                       environment: [:]), true)
        XCTAssertEqual(
            AccountGate.debugClosedOverride(
                arguments: ["Obelisk", "-atc.onboardingDismissed", "YES", "--account-gate", "closed"],
                environment: underXCTest),
            true,
            "--account-gate closed must win over the onboarding token and over the XCTest host")
    }

    /// Every UI test but the fresh-install ones passes `-atc.onboardingDismissed`, and none of
    /// them knows the gate exists. The token itself opens it, whatever value follows: looked for
    /// on the command line, because a `-key value` argument read through UserDefaults lands in
    /// the argument domain (see `DownloadPolicy`).
    func testAUITestLaunchIsOpenedWithoutBeingAsked() {
        XCTAssertEqual(AccountGate.debugClosedOverride(arguments: ["Obelisk", "-atc.onboardingDismissed", "YES"],
                                                       environment: [:]), false)
        XCTAssertEqual(AccountGate.debugClosedOverride(arguments: ["Obelisk", "-atc.onboardingDismissed", "NO"],
                                                       environment: [:]), false,
                       "the token opens the gate, not its value: ConsoleUITests passes NO")
    }

    /// The app that hosts the unit tests is opened too, or a signed test run on a fresh simulator
    /// would host this whole suite in an app that is showing its sign-in screen and asking the
    /// account server whether it is there.
    func testTheUnitTestHostIsOpened() {
        XCTAssertEqual(AccountGate.debugClosedOverride(arguments: ["Obelisk"], environment: underXCTest), false)
    }

    /// An ordinary debug run decides from the latch, like a release build.
    func testAnOrdinaryLaunchIsLeftToTheLatch() {
        XCTAssertNil(AccountGate.debugClosedOverride(arguments: ["Obelisk"], environment: [:]))
        XCTAssertNil(AccountGate.debugClosedOverride(arguments: ["Obelisk", "--reset-widgets"],
                                                     environment: ["HOME": "/var/mobile"]))
        XCTAssertNil(AccountGate.debugClosedOverride(arguments: ["Obelisk", "--account-gate"], environment: [:]),
                     "the flag as the last argument has no value and decides nothing")
        XCTAssertNil(
            AccountGate.debugClosedOverride(arguments: ["Obelisk", "--account-gate-reach", "no",
                                                        "--account-gate-motion", "parked"],
                                            environment: [:]),
            "pinning a proof must not be read as opening or closing the gate")
    }

    func testTheForcedReachIsParsed() {
        XCTAssertEqual(AccountGate.debugForcedReach(arguments: ["Obelisk", "--account-gate-reach", "yes"]),
                       AccountGate.ForcedReach.yes)
        XCTAssertEqual(AccountGate.debugForcedReach(arguments: ["Obelisk", "--account-gate-reach", "no"]),
                       AccountGate.ForcedReach.no)
        XCTAssertEqual(AccountGate.debugForcedReach(arguments: ["Obelisk", "--account-gate-reach", "hang"]),
                       AccountGate.ForcedReach.hang)
        XCTAssertNil(AccountGate.debugForcedReach(arguments: ["Obelisk", "--account-gate", "closed"]),
                     "with no flag the real probe runs")
        XCTAssertNil(AccountGate.debugForcedReach(arguments: ["Obelisk", "--account-gate-reach"]))
    }

    func testTheForcedMotionIsParsed() {
        XCTAssertEqual(AccountGate.debugForcedMotion(arguments: ["Obelisk", "--account-gate-motion", "parked"]),
                       AccountGate.ForcedMotion.parked)
        XCTAssertEqual(AccountGate.debugForcedMotion(arguments: ["Obelisk", "--account-gate-motion", "moving"]),
                       AccountGate.ForcedMotion.moving)
        XCTAssertEqual(AccountGate.debugForcedMotion(arguments: ["Obelisk", "--account-gate-motion", "unknown"]),
                       AccountGate.ForcedMotion.unknown)
        XCTAssertNil(AccountGate.debugForcedMotion(arguments: ["Obelisk", "--account-gate", "closed"]),
                     "with no flag the real position is used")
        XCTAssertNil(AccountGate.debugForcedMotion(arguments: ["Obelisk", "--account-gate-motion"]))
    }
    #endif
}

/// What the app remembers about flying across a restart.
///
/// iOS jettisons a backgrounded app in the air as a matter of routine, and the relaunch decides the
/// gate before the first new GPS fix arrives. Without this marker that launch reads "not moving".
/// The marker can only open: every test here is either "it vouches when it should" or "a wrong
/// value or a wrong clock makes it stop vouching", never the reverse.
final class AccountGateFlightMarkerTests: XCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!
    private let stamped = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        // A suite of its own: the real keys decide whether the app this test run is hosted in
        // would have shown its sign-in screen, and must not be touched.
        suite = "AccountGateFlightMarkerTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    private func stamp(_ speedKt: Double?, recording: Bool = false, after seconds: TimeInterval = 0) {
        AccountGate.FlightMarker.stamp(speedKt: speedKt, recording: recording, defaults: defaults,
                                       now: stamped.addingTimeInterval(seconds))
    }

    private func moved(after seconds: TimeInterval) -> Bool {
        AccountGate.FlightMarker.movedRecently(defaults: defaults, now: stamped.addingTimeInterval(seconds))
    }

    private func flew(after seconds: TimeInterval) -> Bool {
        AccountGate.FlightMarker.flewRecently(defaults: defaults, now: stamped.addingTimeInterval(seconds))
    }

    /// A device that has never moved vouches for nothing. An unset key must not read as a time.
    func testNothingStampedVouchesForNothing() {
        XCTAssertFalse(moved(after: 0))
        XCTAssertFalse(flew(after: 0))
    }

    /// Five knots is moving, thirty is flying, and below five nothing is written.
    func testFiveKnotsIsMovingAndThirtyIsFlying() {
        stamp(4.9)
        XCTAssertFalse(moved(after: 1), "4.9 kt is GPS noise on a parked aircraft, not movement")
        XCTAssertFalse(flew(after: 1))

        stamp(5)
        XCTAssertTrue(moved(after: 1))
        XCTAssertFalse(flew(after: 1), "a taxi is not a flight: the sign-in screen may still be shown")

        stamp(29.9)
        XCTAssertFalse(flew(after: 1))

        stamp(30)
        XCTAssertTrue(moved(after: 1))
        XCTAssertTrue(flew(after: 1),
                      "30 kt was stamped and the marker does not say flying. This is what keeps "
                      + "the sign-in screen away from a relaunch at altitude.")
    }

    /// A recording counts as moving at any speed, and with no speed at all, as it does in
    /// `AppModel.isAircraftMoving`. It is not proof of flying.
    func testARecordingCountsAsMovingAtAnySpeed() {
        stamp(nil, recording: true)
        XCTAssertTrue(moved(after: 1))
        XCTAssertFalse(flew(after: 1))
    }

    /// No speed and no recording is not evidence of anything.
    func testNoSpeedAndNoRecordingStampsNothing() {
        stamp(nil)
        stamp(0)
        XCTAssertFalse(moved(after: 1))
        XCTAssertFalse(flew(after: 1))
    }

    /// A stamp vouches for under an hour, then stops.
    func testAStampVouchesForUnderAnHour() {
        stamp(120)
        XCTAssertTrue(moved(after: 3599))
        XCTAssertTrue(flew(after: 3599))
        XCTAssertFalse(moved(after: 3600))
        XCTAssertFalse(flew(after: 3600),
                       "an aircraft that last flew an hour ago is parked: the marker must let go, "
                       + "or one flight would switch the account requirement off for good")
    }

    /// A stamp counts for an hour either side of the clock. So a clock that was changed can make
    /// the marker stop vouching, or vouch for up to two hours in all (set back 59 minutes just
    /// after a stamp, it vouches for about 119 real minutes). It cannot make it vouch for longer
    /// than that, and nothing it does can close anything.
    func testAWrongClockCannotMakeItVouchForLonger() {
        stamp(120)
        XCTAssertTrue(flew(after: -1800), "the clock went back half an hour: still inside the hour")
        XCTAssertFalse(flew(after: -7200), "the clock went back two hours: no longer vouching")
        XCTAssertFalse(flew(after: 86_400 * 365))
        XCTAssertFalse(moved(after: -7200))
    }

    /// Slowing down does not erase what was seen. The stamp is the LAST time the aircraft was that
    /// fast, and a later slow sample must neither clear it nor move it forward.
    func testSlowingDownDoesNotEraseOrRefreshTheStamp() {
        stamp(120)
        stamp(0, after: 600)
        stamp(nil, after: 900)
        XCTAssertTrue(flew(after: 1000), "a slow sample cleared the flying stamp")
        XCTAssertTrue(flew(after: 3599))
        XCTAssertFalse(flew(after: 3600), "a slow sample moved the flying stamp forward")

        stamp(8, after: 1200)
        XCTAssertTrue(moved(after: 1200 + 3599), "a taxi at 8 kt refreshes the moving stamp")
        XCTAssertFalse(flew(after: 3600), "and must not refresh the flying one")
    }

    /// A value this code never wrote vouches for nothing.
    func testAValueOfTheWrongTypeVouchesForNothing() {
        defaults.set("an hour ago", forKey: AccountGate.FlightMarker.movingKey)
        defaults.set(Data("1800000000".utf8), forKey: AccountGate.FlightMarker.flyingKey)
        XCTAssertFalse(moved(after: 0))
        XCTAssertFalse(flew(after: 0))
    }

    func testResetClearsBothStamps() {
        stamp(120)
        AccountGate.FlightMarker.resetForTests(defaults: defaults)
        XCTAssertFalse(moved(after: 1))
        XCTAssertFalse(flew(after: 1))
        XCTAssertNil(defaults.object(forKey: AccountGate.FlightMarker.movingKey))
        XCTAssertNil(defaults.object(forKey: AccountGate.FlightMarker.flyingKey))
    }

    /// The keys, pinned by value: a rename drops the marker of every aircraft in the air at the
    /// moment it updates.
    func testTheMarkerLivesWhereItAlwaysHas() {
        XCTAssertEqual(AccountGate.FlightMarker.movingKey, "atc.account.lastMovingAt")
        XCTAssertEqual(AccountGate.FlightMarker.flyingKey, "atc.account.lastFlyingAt")
    }
}

/// "Parked" has to be PROVEN before the sign-in screen may withhold its exit.
///
/// ⚠️ A FIX WITHOUT A SPEED DOES NOT MEAN PARKED. `Core/GPSMotion.swift` says so in capitals. An
/// iPad with only the cockpit Wi-Fi to go on gets a coarse position with no speed, possibly mapped
/// to the home hangar, and it gets the same one at 9,000 ft. If that ever counts as standing still,
/// a pilot in flight with a working connection meets a sign-in screen with no way past it. These
/// tests are the ones that stand between that and a release.
final class AccountGateParkedTests: XCTestCase {

    private let config = AccountGate.ExitWatch.Config()
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let ramp = Coord(lat: 42.3656, lon: -71.0096)
    /// About 22 m north of `ramp`: GPS wander on a parked aircraft.
    private let nearby = Coord(lat: 42.3658, lon: -71.0096)
    /// About 330 m north of `ramp`: somewhere else.
    private let elsewhere = Coord(lat: 42.3686, lon: -71.0096)

    private var parked = AccountGate.ParkedWatch()

    override func setUp() {
        super.setUp()
        parked = AccountGate.ParkedWatch()
    }

    private func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

    private func fix(heardAt seconds: TimeInterval, speedKt: Double?, accuracyM: Double?,
                     isDoubted: Bool = false) -> AccountGate.MotionSample {
        AccountGate.MotionSample(coord: ramp, heardAt: at(seconds), speedKt: speedKt,
                                 accuracyM: accuracyM, isDoubted: isDoubted)
    }

    private func counts(speedKt: Double?, accuracyM: Double?, isDoubted: Bool = false) -> Bool {
        fix(heardAt: 0, speedKt: speedKt, accuracyM: accuracyM, isDoubted: isDoubted)
            .countsTowardParked(config)
    }

    /// A stopped, satellite-grade fix heard `seconds` after the start and read the moment it
    /// arrived. Returns whether parked is proven as of then.
    private func hear(at seconds: TimeInterval, coord: Coord? = nil) -> Bool {
        let sample = AccountGate.MotionSample(coord: coord ?? ramp, heardAt: at(seconds), speedKt: 0,
                                              accuracyM: 5, isDoubted: false)
        return parked.note(sample, now: at(seconds), config: config)
    }

    /// The last fix again, `seconds` after the start: nothing new has been heard since.
    private func reread(_ sample: AccountGate.MotionSample, at seconds: TimeInterval) -> Bool {
        parked.note(sample, now: at(seconds), config: config)
    }

    // MARK: MotionSample.countsTowardParked

    /// THE COCKPIT WI-FI CASE. No speed and 65 m is what Wi-Fi positioning gives; it does not
    /// count. No speed and 20 m is a satellite fix whose receiver simply reported no speed; it does.
    func testAFixWithoutASpeedCountsOnlyWhenItIsSatelliteGrade() {
        XCTAssertFalse(counts(speedKt: nil, accuracyM: 65),
                       "a 65 m fix with no speed counted toward parked. That is the fix a "
                       + "Wi-Fi-only iPad gets in flight on the cockpit Wi-Fi: see MotionSample.")
        XCTAssertTrue(counts(speedKt: nil, accuracyM: 20))
        XCTAssertTrue(counts(speedKt: nil, accuracyM: 30), "30 m is the line, and it is inside it")
        XCTAssertFalse(counts(speedKt: nil, accuracyM: 30.5))
        XCTAssertFalse(counts(speedKt: nil, accuracyM: nil),
                       "no speed and no accuracy is no evidence at all")
        XCTAssertFalse(counts(speedKt: nil, accuracyM: -1),
                       "CoreLocation's -1 means the position is invalid, not that it is perfect")
    }

    /// A speed measured with the fix settles it: under five knots counts, five or more does not.
    func testAMeasuredSpeedCountsBelowFiveKnots() {
        XCTAssertTrue(counts(speedKt: 0, accuracyM: 65), "a measured 0 kt counts at any usable accuracy")
        XCTAssertTrue(counts(speedKt: 0, accuracyM: nil), "a Stratux fix carries no accuracy and counts as good")
        XCTAssertTrue(counts(speedKt: 4.9, accuracyM: 5))
        XCTAssertFalse(counts(speedKt: 5, accuracyM: 5), "five knots is moving, as everywhere else in the app")
        XCTAssertFalse(counts(speedKt: 6, accuracyM: 5))
        XCTAssertFalse(counts(speedKt: 110, accuracyM: 5))
        XCTAssertFalse(counts(speedKt: 0, accuracyM: 150), "a 150 m fix cannot say where the aircraft is")
        XCTAssertFalse(counts(speedKt: 0, accuracyM: -1),
                       "CoreLocation's -1 means the position is invalid, with a speed or without one")
    }

    /// A speed that is not a speed counts for nothing. CoreLocation reports -1 for "no speed", and
    /// reading that as "slower than five knots" is the same mistake as reading no speed as parked.
    func testASpeedThatIsNotASpeedDoesNotCount() {
        XCTAssertFalse(counts(speedKt: -1, accuracyM: 5),
                       "-1 is CoreLocation's \"speed unknown\". It must not read as standing still.")
        XCTAssertFalse(counts(speedKt: Double.nan, accuracyM: 5))
        XCTAssertFalse(counts(speedKt: Double.infinity, accuracyM: 5))
    }

    /// A position the integrity monitor does not trust, or that iOS is blurring on purpose, never
    /// counts, however still and however precise it claims to be. A spoofed standstill is the
    /// cheapest way to put a wall in front of an aircraft in flight.
    func testADoubtedFixNeverCounts() {
        XCTAssertFalse(counts(speedKt: 0, accuracyM: 5, isDoubted: true))
        XCTAssertFalse(counts(speedKt: nil, accuracyM: 5, isDoubted: true))
        XCTAssertFalse(counts(speedKt: 0, accuracyM: nil, isDoubted: true))
    }

    // MARK: ParkedWatch

    /// ONE OLD FIX READ EVERY SECOND IS ONE FIX. A receiver that has gone quiet leaves its last
    /// position on the books, and the view reads it once a second. Eight reads must not prove
    /// eight seconds of standing still, or a receiver that died on the ramp vouches for an
    /// aircraft that has since taken off.
    func testOneFixReadEightTimesNeverProvesParked() {
        let only = fix(heardAt: 0, speedKt: 0, accuracyM: 5)
        for second in 0..<30 {
            XCTAssertFalse(reread(only, at: TimeInterval(second)),
                           "one fix heard at 0 s proved parked when read again at \(second) s. Count "
                           + "fixes by when the receiver spoke (heardAt), not by how often they are read.")
        }
    }

    /// Three fresh fixes, in one place, eight seconds from first to last.
    func testThreeFreshFixesOverTheDwellProveParked() {
        XCTAssertFalse(hear(at: 0))
        XCTAssertFalse(hear(at: 4))
        XCTAssertTrue(hear(at: 8), "three fixes in one place over 8 s is the proof, and it was not accepted")
    }

    /// A proof, once made, holds while the latest fix is still fresh and nothing contradicts it.
    func testTheProofHoldsWhileTheLastFixIsFresh() {
        XCTAssertFalse(hear(at: 0))
        XCTAssertFalse(hear(at: 4))
        XCTAssertTrue(hear(at: 8, coord: nearby), "22 m of wander is the same place")
        XCTAssertTrue(hear(at: 9))
        XCTAssertTrue(hear(at: 10, coord: nearby))
    }

    /// Enough fixes too quickly is not a dwell, and a long enough wait with too few is not either.
    func testBothTheCountAndTheDwellAreNeeded() {
        XCTAssertFalse(hear(at: 0))
        XCTAssertFalse(hear(at: 1))
        XCTAssertFalse(hear(at: 2), "three fixes in two seconds is a glance, not a dwell")
        XCTAssertTrue(hear(at: 8))

        parked = AccountGate.ParkedWatch()
        XCTAssertFalse(hear(at: 20))
        XCTAssertFalse(hear(at: 29), "two fixes nine seconds apart are still only two fixes")
    }

    /// A fix somewhere else starts the proof again from that fix.
    func testAFixThatJumpsStartsTheProofAgain() {
        XCTAssertFalse(hear(at: 0))
        XCTAssertFalse(hear(at: 4))
        XCTAssertFalse(hear(at: 8, coord: elsewhere),
                       "the third fix was 330 m away and parked was proven anyway")
        XCTAssertFalse(hear(at: 12, coord: elsewhere))
        XCTAssertTrue(hear(at: 16, coord: elsewhere), "three fixes over 8 s at the new place")
    }

    /// A proof is held only while fixes keep arriving. The last fix read again once it is more
    /// than ten seconds old clears everything, and the next fix starts from one.
    func testAStaleFixClearsTheProof() {
        XCTAssertFalse(hear(at: 0))
        XCTAssertFalse(hear(at: 4))
        XCTAssertTrue(hear(at: 8))

        let last = fix(heardAt: 8, speedKt: 0, accuracyM: 5)
        XCTAssertTrue(reread(last, at: 18), "ten seconds old is still fresh")
        XCTAssertFalse(reread(last, at: 19),
                       "a fix eleven seconds old still proved parked. A receiver that went quiet "
                       + "on the ramp must stop vouching.")

        XCTAssertFalse(hear(at: 20), "after a lapse the proof starts again from nothing")
        XCTAssertFalse(hear(at: 24))
        XCTAssertTrue(hear(at: 28))
    }

    /// No position at all clears the proof, and so does one fix that does not count.
    func testSilenceOrAFixThatDoesNotCountClearsTheProof() {
        XCTAssertFalse(hear(at: 0))
        XCTAssertFalse(hear(at: 4))
        XCTAssertTrue(hear(at: 8))
        XCTAssertFalse(parked.note(nil, now: at(9), config: config), "no fix is no proof")
        XCTAssertFalse(hear(at: 10), "and the next fix is the first of a new proof")

        parked = AccountGate.ParkedWatch()
        XCTAssertFalse(hear(at: 20))
        XCTAssertFalse(hear(at: 24))
        XCTAssertTrue(hear(at: 28))
        XCTAssertFalse(reread(fix(heardAt: 29, speedKt: 6, accuracyM: 5), at: 29),
                       "the aircraft started to roll at 6 kt and was still called parked")
        XCTAssertFalse(hear(at: 30))
    }
}

/// Whether the sign-in screen offers "Continue without signing in".
///
/// This reducer is the difference between a requirement and a lockout. The screen may withhold
/// its exit only while the app holds BOTH proofs at once: the account host answered a real request
/// within about the last minute (the answer held stands while a re-ask is out), and a fresh,
/// undoubted position has sat still. Everything else, including everything unknown, leads to the
/// exit, at once or within seconds.
///
/// Each test steps the watch the way the view does: one tick a second from a fixed start, never
/// the real clock. A failure here means one of two things. Either a pilot can be held at the
/// sign-in screen when the app cannot fairly ask (in flight, no connection, a device that cannot
/// prove it is parked), or the exit is being offered to everyone and the requirement is gone.
final class AccountGateExitWatchTests: XCTestCase {

    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let ramp = Coord(lat: 42.3656, lon: -71.0096)
    /// With fixes one second apart and an eight-second dwell, the ninth fix is the first one heard
    /// eight seconds after the first.
    private let fixesToProveParked = 9

    private var watch = AccountGate.ExitWatch()
    /// Seconds after `base` at which the next tick lands.
    private var second = 0

    override func setUp() {
        super.setUp()
        watch = AccountGate.ExitWatch()
        second = 0
    }

    private var clock: Date { base.addingTimeInterval(TimeInterval(second)) }

    /// One second passes and the view ticks.
    @discardableResult
    private func step(fix: AccountGate.MotionSample? = nil, moving: Bool = false,
                      flightInProgress: Bool = false,
                      locationUndecided: Bool = false) -> AccountGate.ExitWatch.Verdict {
        let tick = AccountGate.ExitWatch.Tick(now: clock, moving: moving,
                                              flightInProgress: flightInProgress,
                                              locationUndecided: locationUndecided, fix: fix)
        second += 1
        watch.tick(tick)
        return watch.verdict
    }

    /// A stopped, satellite-grade fix heard this very second.
    private func parkedFix() -> AccountGate.MotionSample {
        AccountGate.MotionSample(coord: ramp, heardAt: clock, speedKt: 0, accuracyM: 5, isDoubted: false)
    }

    /// One second passes with a new parked fix in it.
    @discardableResult
    private func stepParked() -> AccountGate.ExitWatch.Verdict {
        step(fix: parkedFix())
    }

    /// The view asked the account host and got this back.
    private func hostAnswers(_ answered: Bool) {
        watch.hostAsked()
        watch.hostAnswered(answered)
    }

    /// The process was not running for `seconds`: the next tick lands that much late.
    private func suspend(for seconds: Int) {
        second += seconds
    }

    /// Both proofs in hand: the host has answered and the aircraft has been seen standing still.
    private func raiseTheWall(file: StaticString = #filePath, line: UInt = #line) {
        hostAnswers(true)
        for fix in 1..<fixesToProveParked {
            XCTAssertEqual(stepParked(), .checking,
                           "fix \(fix) cannot have proven an eight-second dwell yet", file: file, line: line)
        }
        XCTAssertEqual(stepParked(), .required,
                       "the host answered and nine fixes sat still for eight seconds, and the "
                       + "screen is not asking for the account", file: file, line: line)
    }

    // MARK: The start

    func testItStartsCheckingAndWantsTheHostAsked() {
        XCTAssertEqual(watch.verdict, .checking)
        XCTAssertEqual(watch.host, .unasked)
        XCTAssertTrue(watch.needsHostAsk)
        XCTAssertFalse(watch.exitOffered)
    }

    /// One probe at a time: once the view has asked, it must not be told to ask again until that
    /// answer is in, or the host loop fires a request a second.
    func testTheHostIsAskedOnceAtATime() {
        watch.hostAsked()
        XCTAssertEqual(watch.host, .asking)
        XCTAssertFalse(watch.needsHostAsk)
        watch.hostAnswered(true)
        XCTAssertEqual(watch.host, .answered)
        XCTAssertFalse(watch.needsHostAsk)
    }

    // MARK: What offers the exit at once

    /// IN FLIGHT THE EXIT IS THERE AT THE FIRST TICK, whatever else is true, including a host
    /// that answered and a fix that says stopped.
    func testMovingOffersTheExitAtOnce() {
        hostAnswers(true)
        XCTAssertEqual(step(fix: parkedFix(), moving: true), .exitOffered(.moving),
                       "the aircraft is moving and the sign-in screen has no way past it")
        XCTAssertTrue(watch.exitOffered)
    }

    /// A recording that was cut off, or an engine-out engagement still on the books, is a flight
    /// in progress even when the speed has not come back yet after a relaunch.
    func testAFlightInProgressOffersTheExitAtOnce() {
        XCTAssertEqual(step(flightInProgress: true), .exitOffered(.moving))
    }

    /// No connection: the pilot cannot sign in, so the screen must not insist. This arrives from
    /// the host probe, not from a tick, so it must not wait for one.
    func testAHostThatDoesNotAnswerOffersTheExitAtOnce() {
        hostAnswers(false)
        XCTAssertEqual(watch.verdict, .exitOffered(.noConnection),
                       "the account host did not answer and the exit was not offered. Airplane "
                       + "mode, or cockpit Wi-Fi with no internet behind it, would be a lockout.")
        XCTAssertFalse(watch.needsHostAsk, "with the exit on screen there is nothing left to ask")
    }

    /// The pilot tried to sign in and the service did not meet them (`leavesSignInUnanswered`).
    func testASignInThatWentUnansweredOffersTheExitAtOnce() {
        watch.signInWentUnanswered()
        XCTAssertEqual(watch.verdict, .exitOffered(.signInUnanswered))

        watch = AccountGate.ExitWatch()
        second = 0
        raiseTheWall()
        watch.signInWentUnanswered()
        XCTAssertEqual(watch.verdict, .exitOffered(.signInUnanswered),
                       "even with both proofs in hand: the probe reached the host, the sign-in did not")
    }

    // MARK: The only wall

    /// Host answered AND parked proven: the one state with no exit. If this never happens the
    /// account is not required of anybody.
    func testHostAndParkedTogetherAreRequired() {
        raiseTheWall()
        XCTAssertFalse(watch.exitOffered)

        for tick in 0..<300 {
            if watch.needsHostAsk { hostAnswers(true) }
            XCTAssertEqual(stepParked(), .required,
                           "the wall fell \(tick) s after it was built with both proofs still arriving")
        }
    }

    /// Parked without the host is not a wall: after the window the exit is offered.
    func testParkedWithoutTheHostElapsesToTheExit() {
        watch.hostAsked()                                   // and it never comes back
        for _ in 1..<watch.config.windowTicks {
            XCTAssertEqual(stepParked(), .checking)
        }
        XCTAssertEqual(stepParked(), .exitOffered(.noConnection),
                       "a probe that hangs must end in the exit when the window closes, not in a "
                       + "spinner that lasts as long as the timeout does")
    }

    /// The host without parked is not a wall either. This is every device that cannot prove it is
    /// standing still: Location off, indoors, a Wi-Fi-only iPad.
    func testTheHostWithoutParkedElapsesToTheExit() {
        hostAnswers(true)
        for _ in 1..<watch.config.windowTicks {
            XCTAssertEqual(step(), .checking)
        }
        XCTAssertEqual(step(), .exitOffered(.cannotConfirmParked))
    }

    /// Neither proof: the exit, and the reason says connection, because that is the one the pilot
    /// can do something about.
    func testNothingProvenElapsesToTheExit() {
        for _ in 1..<watch.config.windowTicks {
            XCTAssertEqual(step(), .checking)
        }
        XCTAssertEqual(step(), .exitOffered(.noConnection))
    }

    /// THE COCKPIT WI-FI CASE, end to end. The host answers (there is internet), and the only
    /// position is a coarse one with no speed. That must never become the wall.
    func testACoarseFixWithNoSpeedNeverBuildsTheWall() {
        hostAnswers(true)
        for tick in 1..<watch.config.windowTicks {
            let coarse = AccountGate.MotionSample(coord: ramp, heardAt: clock, speedKt: nil,
                                                  accuracyM: 65, isDoubted: false)
            XCTAssertEqual(step(fix: coarse), .checking,
                           "a 65 m fix with no speed built the wall at tick \(tick)")
        }
        let coarse = AccountGate.MotionSample(coord: ramp, heardAt: clock, speedKt: nil,
                                              accuracyM: 65, isDoubted: false)
        XCTAssertEqual(step(fix: coarse), .exitOffered(.cannotConfirmParked))
    }

    /// One fix that stopped updating, read every second, never builds the wall.
    func testOneFixReadEverySecondNeverBuildsTheWall() {
        hostAnswers(true)
        let frozen = parkedFix()
        for _ in 1..<watch.config.windowTicks {
            XCTAssertEqual(step(fix: frozen), .checking)
        }
        XCTAssertEqual(step(fix: frozen), .exitOffered(.cannotConfirmParked))
    }

    /// The timings the view runs with, and the room between them.
    ///
    /// `AccountGateUITests` waits on these numbers, so a change here needs its timeouts looked at.
    /// And the proof of parked must fit inside the window: if it could not, the exit would always
    /// be offered first and the account would be required of nobody.
    func testTheDefaultTimingsLeaveRoomToBuildTheWall() {
        let config = AccountGate.ExitWatch.Config()
        XCTAssertEqual(config.windowTicks, 20)
        XCTAssertEqual(config.watchdogTicks, 45)
        XCTAssertLessThan(fixesToProveParked, config.windowTicks,
                          "parked takes \(fixesToProveParked) ticks to prove and the window offers the "
                          + "exit after \(config.windowTicks): the wall can never be built")
        XCTAssertEqual(TimeInterval(fixesToProveParked - 1), config.parkedDwellS,
                       "this file's fixesToProveParked no longer matches the dwell: update it")
        XCTAssertGreaterThan(config.watchdogTicks, config.windowTicks,
                             "the watchdog is the backstop for a window that is waiting, so it "
                             + "must be the longer of the two")
        XCTAssertLessThanOrEqual(config.maxSpeedlessAccuracyM, 30,
                                 "a fix with no speed counts only when it is satellite-grade; "
                                 + "Wi-Fi positioning is about 65 m")
    }

    /// The reducer runs on the config it was given, not on the defaults.
    func testAShorterWindowIsHonoured() {
        var config = AccountGate.ExitWatch.Config()
        config.windowTicks = 3
        watch = AccountGate.ExitWatch(config: config)
        XCTAssertEqual(step(), .checking)
        XCTAssertEqual(step(), .checking)
        XCTAssertEqual(step(), .exitOffered(.noConnection))
    }

    // MARK: An offered exit stays

    /// ONCE OFFERED, NEVER WITHDRAWN. A button that vanishes under a finger is worse than no
    /// button, and "Continue" must never turn back into a wall because a proof arrived late.
    func testAnOfferedExitIsNeverWithdrawn() {
        hostAnswers(true)
        for _ in 0..<watch.config.windowTicks { step() }
        let offered = AccountGate.ExitWatch.Verdict.exitOffered(.cannotConfirmParked)
        XCTAssertEqual(watch.verdict, offered)

        for _ in 0..<60 {
            XCTAssertEqual(stepParked(), offered, "both proofs arrived late and the exit was taken away")
        }
        watch.resumed()
        XCTAssertEqual(watch.verdict, offered, "coming back to the foreground took the exit away")
        suspend(for: 600)
        XCTAssertEqual(stepParked(), offered)
        hostAnswers(false)
        XCTAssertEqual(watch.verdict, offered, "the reason on screen must not change under the pilot")
        watch.signInWentUnanswered()
        XCTAssertEqual(watch.verdict, offered)
        XCTAssertEqual(step(moving: true), offered)
        XCTAssertFalse(watch.needsHostAsk)
    }

    // MARK: A wall that loses a proof

    /// The wall stands only while both proofs do. The fixes stop: back to checking at the next
    /// tick, and the window starts again from there.
    func testLosingTheParkedProofReturnsToCheckingAndThenToTheExit() {
        raiseTheWall()
        for tick in 1..<watch.config.windowTicks {
            XCTAssertEqual(step(), .checking,
                           "tick \(tick) after the fixes stopped: the wall must be down, and the "
                           + "exit not yet due")
        }
        XCTAssertEqual(step(), .exitOffered(.cannotConfirmParked))
    }

    /// The aircraft starts to roll before `moving` catches up: one fix at 6 kt is enough to take
    /// the wall down.
    func testAFixThatIsNoLongerStillTakesTheWallDown() {
        raiseTheWall()
        let rolling = AccountGate.MotionSample(coord: ramp, heardAt: clock, speedKt: 6, accuracyM: 5,
                                               isDoubted: false)
        XCTAssertEqual(step(fix: rolling), .checking)
    }

    /// And from a standing wall, moving opens it at once.
    func testMovingTakesTheWallDownAtOnce() {
        raiseTheWall()
        XCTAssertEqual(step(moving: true), .exitOffered(.moving))
    }

    // MARK: Nothing proven survives a suspension

    /// A WALL PROVEN AT HOME ON WI-FI MUST NOT STILL BE STANDING AT A STRIP WITH NO SIGNAL.
    ///
    /// Ticks further apart than five seconds mean the process was not running in between. Both
    /// proofs are thrown away, the host is asked again, and with no answer the exit follows.
    func testAGapBetweenTicksForgetsBothProofs() {
        raiseTheWall()
        suspend(for: 6)
        XCTAssertEqual(stepParked(), .checking,
                       "the app was suspended and came back still holding the wall it proved before")
        XCTAssertEqual(watch.host, .unasked)
        XCTAssertTrue(watch.needsHostAsk, "after a suspension the host must be asked again")

        watch.hostAsked()                                   // no signal here: it never comes back
        for _ in 2..<watch.config.windowTicks {
            XCTAssertEqual(stepParked(), .checking)
        }
        XCTAssertEqual(stepParked(), .exitOffered(.noConnection))
    }

    /// After a gap, parked has to be proven again from the first fix. The host answering straight
    /// away is not enough on its own.
    func testAfterAGapTheWallHasToBeBuiltAgainFromNothing() {
        raiseTheWall()
        suspend(for: 6)
        XCTAssertEqual(stepParked(), .checking)             // the first fix of the new proof
        hostAnswers(true)
        for fix in 2..<fixesToProveParked {
            XCTAssertEqual(stepParked(), .checking,
                           "fix \(fix) after the gap: the old dwell was carried across a suspension")
        }
        XCTAssertEqual(stepParked(), .required)
    }

    /// A clock that jumps backwards is treated like a gap: nothing measured across it counts.
    func testAClockThatGoesBackwardsForgetsBothProofs() {
        raiseTheWall()
        second -= 100
        XCTAssertEqual(stepParked(), .checking)
        XCTAssertEqual(watch.host, .unasked)
    }

    /// The scene coming back to the foreground does the same without waiting for a tick.
    func testComingBackToTheForegroundForgetsBothProofs() {
        raiseTheWall()
        watch.resumed()
        XCTAssertEqual(watch.verdict, .checking,
                       "the app came back to the foreground still asking for the account on the "
                       + "strength of proofs from before it left")
        XCTAssertEqual(watch.host, .unasked)
        XCTAssertTrue(watch.needsHostAsk)

        hostAnswers(true)
        for _ in 1..<fixesToProveParked {
            XCTAssertEqual(stepParked(), .checking, "the dwell from before the resume was kept")
        }
        XCTAssertEqual(stepParked(), .required)
    }

    /// A host answer that was asked for before the proofs were thrown away is about a moment that
    /// no longer counts. A "yes" from the hangar Wi-Fi must not become half of a wall on the ramp.
    func testAHostAnswerFromBeforeAResetIsIgnored() {
        watch.hostAsked()
        watch.resumed()
        watch.hostAnswered(true)                            // the old request, coming back late
        XCTAssertEqual(watch.host, .unasked, "a late answer was taken as the answer to a question not yet asked")
        XCTAssertTrue(watch.needsHostAsk)

        for _ in 1..<watch.config.windowTicks {
            XCTAssertEqual(stepParked(), .checking,
                           "a host answer from before the reset was used to build the wall")
        }
        XCTAssertEqual(stepParked(), .exitOffered(.noConnection))
    }

    /// The same for a late "no": it says nothing about now, so it neither offers the exit nor
    /// stops the fresh ask.
    func testALateFailureFromBeforeAResetIsIgnoredToo() {
        watch.hostAsked()
        watch.resumed()
        watch.hostAnswered(false)
        XCTAssertEqual(watch.verdict, .checking)
        XCTAssertTrue(watch.needsHostAsk)
    }

    // MARK: The Location prompt

    /// While iOS has its Location question on screen the pilot cannot have answered ours, so the
    /// window does not run. One second short of the watchdog, still checking.
    func testTheWindowWaitsWhileLocationIsUndecided() {
        hostAnswers(true)
        for tick in 1..<watch.config.watchdogTicks {
            XCTAssertEqual(step(locationUndecided: true), .checking,
                           "tick \(tick): the window ran out behind the Location prompt")
        }
    }

    /// ...but a wait must still end. After `watchdogTicks` seconds of unbroken checking the
    /// watchdog offers the exit, so a prompt nobody answers cannot hold the screen. (A return
    /// from the background starts that count again; see `forgetProofs`.)
    func testTheWatchdogEndsTheWaitEvenWhileLocationIsUndecided() {
        hostAnswers(true)
        for _ in 1..<watch.config.watchdogTicks { step(locationUndecided: true) }
        XCTAssertEqual(step(locationUndecided: true), .exitOffered(.cannotConfirmParked),
                       "\(watch.config.watchdogTicks) seconds of checking and no exit: the watchdog did not fire")

        watch = AccountGate.ExitWatch()
        second = 0
        watch.hostAsked()                                   // and the probe hangs as well
        for _ in 1..<watch.config.watchdogTicks { step(locationUndecided: true) }
        XCTAssertEqual(step(locationUndecided: true), .exitOffered(.noConnection))
    }

    /// Once the prompt is answered the window runs in full from there.
    func testTheWindowRunsInFullOnceLocationIsDecided() {
        hostAnswers(true)
        for _ in 0..<5 { step(locationUndecided: true) }
        for _ in 1..<watch.config.windowTicks {
            XCTAssertEqual(step(), .checking)
        }
        XCTAssertEqual(step(), .exitOffered(.cannotConfirmParked))
    }

    // MARK: Asking the host again

    /// A host answer is good for a minute, then it is asked for again. The proof already held
    /// stands while that request is out, so the wall does not flicker every sixty seconds.
    func testTheHostIsAskedAgainAfterAMinuteAndTheWallStandsMeanwhile() {
        hostAnswers(true)
        for tick in 1..<watch.config.hostValidTicks {
            stepParked()
            XCTAssertFalse(watch.needsHostAsk, "the host was asked again after only \(tick) s")
        }
        XCTAssertEqual(stepParked(), .required)
        XCTAssertTrue(watch.needsHostAsk, "a host answer a minute old must be asked for again")

        watch.hostAsked()
        for _ in 0..<5 {
            XCTAssertEqual(stepParked(), .required, "the wall dropped while the host was being asked again")
        }
        watch.hostAnswered(true)
        XCTAssertEqual(watch.host, .answered)
        XCTAssertEqual(stepParked(), .required)
    }

    /// THE CONNECTION WENT AWAY WHILE THE SCREEN WAS UP. The re-ask fails, and the exit is
    /// offered at once: a wall proven a minute ago does not outlive the connection it was proven on.
    func testAFailedReAskOffersTheExit() {
        hostAnswers(true)
        for _ in 0..<watch.config.hostValidTicks { stepParked() }
        XCTAssertEqual(watch.verdict, .required)
        XCTAssertTrue(watch.needsHostAsk)

        hostAnswers(false)
        XCTAssertEqual(watch.verdict, .exitOffered(.noConnection),
                       "the host stopped answering and the sign-in screen still has no way past it")
    }
}
