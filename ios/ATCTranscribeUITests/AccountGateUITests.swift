import XCTest

/// The sign-in screen a device meets when it has not registered an account, met the way a pilot
/// meets it: over the running app, at launch.
///
/// Two things can go wrong with it and they pull in opposite directions. It can be a LOCKOUT: an
/// EFB that will not open in flight, or with no connection, because it wants a sign-in first. Or it
/// can be NOTHING: an exit that is always there, so the account is required of nobody. The policy
/// for both lives in `AccountGate.ExitWatch` and is tested exhaustively in `AccountGateTests`. This
/// file checks the part a unit test cannot: that the screen on the device really is driven by that
/// policy, that the app under it is taken out of the accessibility tree while it is up, and that
/// "Continue without signing in" really opens it. Whether a finger can get through the screen is
/// not something these tests measure (the first rule below says why); that is checked by hand.
///
/// Every launch here pins BOTH proofs the screen acts on, so nothing depends on the network or on
/// what the simulator says about its position:
///
///   • `--account-gate closed`                      → the sign-in screen is up, whatever the latch says.
///   • `--account-gate-reach yes|no`                → what the account host probe answers.
///   • `--account-gate-motion parked|moving|unknown` → what the motion evidence says.
///
/// `-atc.onboardingDismissed YES` is passed as in every other file. On its own it OPENS the gate
/// (that is how every other UI test never meets this screen); the explicit `closed` outranks it.
/// It stays because it also keeps the one-time chart offer off the map these tests finish on.
///
/// Three rules for adding to this file:
///
///   * KNOW WHAT "CANNOT BE REACHED" MEASURES HERE. While the gate is closed `AccountGateLayer`
///     hides the root from accessibility, so the app's controls are not in the tree XCUITest
///     queries at all. `canBeTapped` is `exists && isHittable`, so for those controls it ends at
///     `exists == false` and never asks about touches. Those assertions therefore say "the app
///     underneath is not offered to XCUITest or VoiceOver". They fail if the gate is not closed or
///     if the root stops being hidden. They do NOT fail if a finger could get through: touches are
///     stopped by `allowsHitTesting(false)` and the opaque backdrop, by construction, and that is
///     checked by hand (`HANDOFF_ACCOUNT_REQUIRED.md` §5). Do not word a message here as if a tap
///     had been tried. In the other direction the check is a real one: after Continue the map's
///     controls must exist AND be hittable, so use `canBeTapped`, never bare `exists`, for that.
///   * NEVER ASSERT "CHECKING". It lasts twenty seconds from the first frame, and a launch plus the
///     Location prompt can use those up before the first query runs. Assert where the screen ends
///     up, with a timeout that covers the window (20 s) and the watchdog behind it (45 s).
///   * ALWAYS PIN THE MOTION. At thirty knots of real speed the screen dismisses itself, and a
///     simulator left with a moving location (`simctl location start`) is at thirty knots. A
///     launch with `--account-gate-motion` is exempt from that (`AccountGateView.tickOnce`); a
///     launch without it is not.
final class AccountGateUITests: XCTestCase {

    /// The app coming up at all, on a loaded simulator. The same order as the other files' waits.
    private let launchTimeout: TimeInterval = 60
    /// Longer than the watchdog (45 s), which is itself longer than the window (20 s). See
    /// `AccountGate.ExitWatch.Config`; `AccountGateTests` pins both numbers.
    private let verdictTimeout: TimeInterval = 70

    override func setUp() { continueAfterFailure = false }

    private func launch(reach: String, motion: String) -> XCUIApplication {
        let app = XCUIApplication()
        // `-atc.map.zoomControls YES`: the zoom stack is how these tests know the map can be used,
        // and it is a persisted pilot setting that an earlier run may have left switched off.
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "--start-tab", "map",
                                "-atc.map.zoomControls", "YES",
                                "--account-gate", "closed",
                                "--account-gate-reach", reach,
                                "--account-gate-motion", motion]
        app.launch()
        // The system's Location question sits above everything, this screen included, and takes
        // the tap meant for Continue.
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        return app
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// `exists` first: asking a missing element whether it is hittable is not a question XCUITest
    /// always answers quietly.
    private func canBeTapped(_ element: XCUIElement) -> Bool {
        element.exists && element.isHittable
    }

    private func becomesTappable(_ element: XCUIElement, within timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if canBeTapped(element) { return true }
            Thread.sleep(forTimeInterval: 0.5)
        }
        return canBeTapped(element)
    }

    /// The sign-in screen is up, it is the real one, and the app under it is not in the
    /// accessibility tree. That last part is what is measured; no tap is tried (see the rules above).
    private func assertTheSignInScreenCoversTheApp(_ app: XCUIApplication,
                                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(el(app, "account-gate-title").waitForExistence(timeout: launchTimeout),
                      "launched with --account-gate closed and no sign-in screen came up. Either "
                      + "the flag is no longer parsed (AccountGate.debugClosedOverride, DEBUG only), "
                      + "or the pinned motion no longer stops the screen taking itself away at "
                      + "speed (AccountGateView.tickOnce).",
                      file: file, line: line)
        // PRESENCE: a way in, and the reason for asking.
        XCTAssertTrue(el(app, "account-email").exists,
                      "the sign-in screen has no sign-in form on it", file: file, line: line)
        XCTAssertTrue(el(app, "account-notice").exists,
                      "the sign-in screen does not say why it is asking", file: file, line: line)
        // ABSENCE: nothing of the app underneath is offered to accessibility while it is up.
        XCTAssertFalse(canBeTapped(app.buttons["map-zoom-in"]),
                       "the map's controls are in the accessibility tree and hittable while the "
                       + "sign-in screen is up: the gate is not closed, or the root is no longer "
                       + "hidden under it (AccountGateLayer)",
                       file: file, line: line)
        XCTAssertFalse(canBeTapped(app.buttons["settings-button"]),
                       "the Settings button is in the accessibility tree and hittable while the "
                       + "sign-in screen is up (AccountGateLayer)",
                       file: file, line: line)
    }

    /// Tap Continue and land on a map that works.
    private func continueWithoutSigningIn(_ app: XCUIApplication,
                                          file: StaticString = #filePath, line: UInt = #line) {
        let wayPast = app.buttons["account-gate-continue"]
        XCTAssertTrue(becomesTappable(wayPast, within: 10),
                      "Continue is on the sign-in screen but cannot be tapped", file: file, line: line)
        wayPast.tap()

        // PRESENCE: the app is there and takes touches.
        XCTAssertTrue(becomesTappable(app.buttons["map-zoom-in"], within: 40),
                      "Continue was tapped and the map cannot be used. An offered exit must open "
                      + "the app every time (AccountStore.continueWithoutSigningIn has no guard).",
                      file: file, line: line)
        // ABSENCE: the screen is gone, not just see-through.
        XCTAssertFalse(canBeTapped(wayPast),
                       "the sign-in screen is still taking touches after Continue",
                       file: file, line: line)
        XCTAssertFalse(canBeTapped(el(app, "account-gate-title")),
                       "the sign-in screen is still up after Continue", file: file, line: line)
    }

    // MARK: The exits

    /// NO CONNECTION. The pilot cannot sign in, so the screen must not insist, even with the
    /// aircraft provably parked. This is airplane mode on the ramp, and a strip with no signal.
    func testWithNoConnectionTheExitIsOfferedAndOpensTheApp() {
        let app = launch(reach: "no", motion: "parked")
        assertTheSignInScreenCoversTheApp(app)

        XCTAssertTrue(app.buttons["account-gate-continue"].waitForExistence(timeout: verdictTimeout),
                      "the account host did not answer and Continue never appeared: with no "
                      + "connection this screen is a lockout")
        continueWithoutSigningIn(app)
    }

    /// IN FLIGHT. A moving aircraft is offered the exit whatever the connection says, and the
    /// exit opens the app.
    func testAMovingAircraftIsOfferedTheExitAndItOpensTheApp() {
        let app = launch(reach: "yes", motion: "moving")
        assertTheSignInScreenCoversTheApp(app)

        XCTAssertTrue(app.buttons["account-gate-continue"].waitForExistence(timeout: verdictTimeout),
                      "the aircraft is moving and Continue never appeared: the EFB would not open "
                      + "in flight")
        continueWithoutSigningIn(app)
    }

    /// CANNOT PROVE PARKED. There is a connection, but nothing says the aircraft is standing
    /// still: Location is off, or the iPad has only the cockpit Wi-Fi to go on. After the window
    /// the exit is offered, because unknown must never be treated as parked.
    func testWhenParkedCannotBeConfirmedTheExitComesAfterTheWindow() {
        let app = launch(reach: "yes", motion: "unknown")
        assertTheSignInScreenCoversTheApp(app)

        let wayPast = app.buttons["account-gate-continue"]
        XCTAssertTrue(wayPast.waitForExistence(timeout: verdictTimeout),
                      "nothing proved the aircraft parked and Continue never appeared. The window "
                      + "(20 s) and the watchdog (45 s) should both have offered it by now.")
        XCTAssertTrue(becomesTappable(wayPast, within: 10), "Continue is there but cannot be tapped")
    }

    // MARK: The wall

    /// CONNECTED AND PARKED: the one case with no way past, and the reason the requirement means
    /// anything. Pairs the absence of Continue with the presence of the line that says why, so
    /// this cannot pass on a screen that simply failed to draw its footer.
    func testWithAConnectionAndAParkedAircraftThereIsNoWayPast() {
        let app = launch(reach: "yes", motion: "parked")
        assertTheSignInScreenCoversTheApp(app)

        // PRESENCE: the screen says a sign-in is needed. Nine seconds of standing still come first.
        XCTAssertTrue(el(app, "account-gate-required").waitForExistence(timeout: verdictTimeout),
                      "the host answers and the aircraft is parked, and the screen never said a "
                      + "sign-in is needed. If Continue is on screen instead, the forced reach or "
                      + "motion is not reaching the watch (AccountGateView.probe / currentTick).")
        // ABSENCE: no exit.
        let wayPast = app.buttons["account-gate-continue"]
        XCTAssertFalse(canBeTapped(wayPast),
                       "Continue is offered to a parked aircraft with a connection: the account "
                       + "is required of nobody")

        // And it is a wall, not a slow exit: still none once the window has long run out.
        Thread.sleep(forTimeInterval: 15)
        XCTAssertFalse(canBeTapped(wayPast), "Continue appeared after a wait with both proofs still in hand")
        XCTAssertFalse(canBeTapped(app.buttons["map-zoom-in"]),
                       "the map's controls came back into the accessibility tree, hittable, "
                       + "without a sign-in or a tap on Continue")
        XCTAssertTrue(el(app, "account-gate-title").exists, "the sign-in screen went away by itself")
    }
}
