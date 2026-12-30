import XCTest

/// Warnings that used to go missing: the storm banner off the Map tab, everything under an open plate menu, and
/// the top bar of a phone held sideways with the winds on.
final class SafetyBannerUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    private func launch(_ extra: [String], _ side: UIDeviceOrientation = .portrait) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets"] + extra
        XCUIDevice.shared.orientation = side
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        return app
    }

    private func all(_ app: XCUIApplication, _ id: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: id)
    }

    private func snap(_ name: String) {
        let s = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); s.name = name; s.lifetime = .keepAlways; add(s)
    }

    private func assertInWindow(_ app: XCUIApplication, _ e: XCUIElement, _ what: String) {
        let w = app.windows.firstMatch.frame
        XCTAssertTrue(w.insetBy(dx: -1, dy: -1).contains(e.frame), "\(what) is off the screen: \(e.frame) in \(w)")
    }

    /// The close buttons a pilot can see and press. The map screen stays loaded behind the other tabs with its own
    /// banner, and the test runner counts that one too.
    private func closers(_ app: XCUIApplication) -> [XCUIElement] {
        all(app, "convective-dismiss").allElementsBoundByIndex.filter(\.isHittable)
    }

    private let storms = ["--demo-storms", "--hold-ownship", "42.5", "-77.0", "39000", "270", "300"]

    // MARK: the storm banner

    /// Every tab, once each. The close button stands for the banner: it is the part a second copy would double.
    func testTheStormBannerIsOnEveryTabOnce() {
        let app = launch(storms + ["--start-tab", "map"])
        XCTAssertTrue(all(app, "convective-dismiss").firstMatch.waitForExistence(timeout: 40), "no storm to test with")
        let tabs = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tab-'")).allElementsBoundByIndex
            .map(\.identifier)
        XCTAssertGreaterThan(tabs.count, 3)
        for id in tabs.prefix(12) {
            app.buttons[id].tap()
            sleep(1)
            XCTAssertEqual(closers(app).count, 1, id)
            assertInWindow(app, app.buttons[id], id)
            snap("storm-\(id)")
        }
        // Closed on one screen is closed on all of them.
        closers(app).first?.tap()
        for id in tabs.prefix(12) {
            app.buttons[id].tap()
            XCTAssertEqual(all(app, "convective-dismiss").count, 0, id)
        }
    }

    /// The full-screen plate covers the tab bar. It is where a pilot is looking when a storm matters.
    func testTheStormBannerIsOnTheFullScreenPlate() {
        let app = launch(storms + ["--preview-plate-full", "KBOS", "00058IL4R.PDF"])
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 60), "the plate never opened")
        XCTAssertTrue(all(app, "convective-dismiss").firstMatch.waitForExistence(timeout: 30))
        snap("storm-plate")
        XCTAssertEqual(closers(app).count, 1)
    }

    // MARK: the plate menu

    private let bostonILS = ["--start-tab", "map", "--preview-plate", "KBOS", "00058IL4R.PDF", "--plate-menu",
                             "--hold-ownship", "42.25", "-71.08", "3000", "35", "120"]

    func testTheWarningsStayWhileThePlateMenuIsOpen() {
        let app = launch(bostonILS)
        XCTAssertTrue(all(app, "plate-menu").firstMatch.waitForExistence(timeout: 60))
        let sim = all(app, "sim-gps-banner").firstMatch
        XCTAssertTrue(sim.waitForExistence(timeout: 20), "a simulated position has to say so with the menu open too")
        assertInWindow(app, sim, "the simulated-position banner")
        snap("plate-menu-warnings")
    }

    func testMissedIsReachableWhileThePlateMenuIsOpen() {
        let app = launch(bostonILS)
        XCTAssertTrue(all(app, "plate-menu-activate").firstMatch.waitForExistence(timeout: 60))
        all(app, "plate-menu-activate").firstMatch.tap()
        let coded = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'activate-approach-'")).firstMatch
        if coded.waitForExistence(timeout: 5) { coded.tap() }
        let entry = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'activate-entry-'")).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        XCTAssertTrue(all(app, "plate-strip").firstMatch.waitForExistence(timeout: 10), "activating puts the bars back")
        XCTAssertFalse(all(app, "plate-menu").firstMatch.exists)
        snap("approach-active")
        assertInWindow(app, all(app, "sim-gps-banner").firstMatch, "the simulated-position banner, under a whole approach,")

        all(app, "plate-strip").firstMatch.tap()
        XCTAssertTrue(all(app, "plate-menu").firstMatch.waitForExistence(timeout: 5))
        let missed = app.buttons["missed-approach"]
        XCTAssertTrue(missed.exists && missed.isHittable, "no MISSED with the plate menu open")
        assertInWindow(app, missed, "MISSED")
        snap("plate-menu-missed")
        missed.tap()
        XCTAssertTrue(all(app, "efb-suggestion").firstMatch.waitForExistence(timeout: 5), "MISSED did nothing visible")
        XCTAssertTrue(app.buttons["Accept"].isHittable)
        snap("plate-menu-missed-question")
    }

    // MARK: winds on a phone held sideways

    func testTheWindSliderLeavesTheBarsOnTheScreen() {
        for side in [UIDeviceOrientation.landscapeLeft, .portrait] {
            let app = launch(["--start-tab", "map", "--chart-center", "32.9,-97.0", "-atc.map.engine.maplibre", "YES",
                              "-atc.map.wind", "YES"], side)
            let slider = all(app, "wind-altitude-slider").firstMatch
            XCTAssertTrue(slider.waitForExistence(timeout: 40))
            sleep(3)
            snap("wind-\(side.rawValue)")
            assertInWindow(app, slider, "the wind slider")
            assertInWindow(app, all(app, "wind-status-chip").firstMatch, "the wind status")
            assertInWindow(app, app.buttons["emergency-button"], "NRST")
            assertInWindow(app, app.buttons["tab-map"], "the tab bar")
            XCTAssertTrue(app.buttons["emergency-button"].isHittable)
            XCTAssertLessThan(slider.frame.maxY, app.buttons["tab-map"].frame.minY)
            app.terminate()
        }
    }
}
