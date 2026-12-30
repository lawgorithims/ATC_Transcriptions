import XCTest

/// The GPS bar, the banner and the way out of the banner, on the real screen.
final class GPSStatusUITests: XCTestCase {

    private let cruise = ["--start-tab", "map", "--hold-ownship", "42.40", "-71.20", "4500", "35", "110"]

    override func setUp() { continueAfterFailure = false }
    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "-atc.gps.alerts", "YES"] + extra
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        return app
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func snap(_ name: String) {
        let s = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); s.name = name; s.lifetime = .keepAlways; add(s)
    }

    private func assertOnScreen(_ app: XCUIApplication, _ e: XCUIElement) {
        let w = app.windows.firstMatch.frame.insetBy(dx: -1, dy: -1)
        XCTAssertTrue(w.contains(e.frame), "\(e.identifier) \(e.frame) in \(w)")
    }

    /// A bad signal changes the words in the bar. It opens nothing and hides nothing.
    func testEveryStateFitsTheBarAndOpensNoBanner() {
        for (state, word) in [("nominal", "Good"), ("degraded", "Fair"), ("unreliable", "GPS poor"),
                              ("suspect", "GPS doubtful"), ("lost", "No GPS 2 min")] {
            let app = launch(cruise + ["--force-gps-integrity", state])
            let signal = el(app, "gps-signal")
            XCTAssertTrue(signal.waitForExistence(timeout: 60), state)
            sleep(6)
            snap("gps-\(state)")
            assertOnScreen(app, signal)
            XCTAssertTrue(signal.label.contains(word), "\(state): \(signal.label)")
            XCTAssertFalse(el(app, "gps-integrity-silence").exists, state)
            app.terminate()
        }
    }

    func testCloseAndSilence() {
        for alert in ["lost", "interference", "false"] {
            let app = launch(cruise + ["--force-gps-alert", alert])
            let silence = el(app, "gps-integrity-silence"), close = el(app, "gps-integrity-dismiss")
            XCTAssertTrue(silence.waitForExistence(timeout: 60), alert)
            sleep(3)
            snap("banner-\(alert)")
            for b in [silence, close] {
                XCTAssertGreaterThanOrEqual(b.frame.width, 43.5)
                XCTAssertGreaterThanOrEqual(b.frame.height, 43.5)
                assertOnScreen(app, b)
            }
            silence.tap()
            XCTAssertTrue(silence.waitForNonExistence(timeout: 5))
            sleep(7)                                                    // past the next status tick
            XCTAssertFalse(silence.exists, "silenced means silenced")
            snap("silenced-\(alert)")
            // Where to turn them back on: tap the signal box.
            el(app, "gps-signal").tap()
            let turnOn = el(app, "gps-alerts-switch")
            XCTAssertTrue(turnOn.waitForExistence(timeout: 5))
            sleep(1)
            snap("popover-\(alert)")
            turnOn.tap()
            XCTAssertTrue(silence.waitForExistence(timeout: 5), "back on, and the alert is still true")
            app.terminate()
        }
    }

    /// With GPS lost the course starts behind the airplane, and the question has to say so.
    func testDirectToNamesAnOldPosition() {
        let app = launch(cruise + ["--force-gps-integrity", "lost", "--open-route-map", "--demo-flightplan", "--probe-ident", "KBOS"])
        let direct = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Direct-To'")).firstMatch
        XCTAssertTrue(direct.waitForExistence(timeout: 60))
        sleep(2)
        direct.tap()
        let words = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'your last GPS position, 2 min old'")).firstMatch
        XCTAssertTrue(words.waitForExistence(timeout: 8))
        snap("direct-to-old")
        app.buttons["Cancel"].firstMatch.tap()
    }

    func testTheSettingIsInGeneral() {
        let app = launch(["--start-tab", "map", "--open-settings"])
        let general = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'GPS alerts'")).firstMatch
        guard general.waitForExistence(timeout: 30) else { return XCTFail("the settings list does not name GPS alerts") }
        snap("settings")
        general.tap()
        let toggle = el(app, "gps-alerts-toggle")
        for _ in 0..<6 where !(toggle.exists && toggle.isHittable) { app.swipeUp() }
        XCTAssertTrue(toggle.exists)
        snap("settings-general")
    }
}
