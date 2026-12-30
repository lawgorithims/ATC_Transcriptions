import XCTest

/// The day the chart server is gone: from no charts at all to one compiled on the device from the FAA's file, and the same for procedures, plates and airports.
///
/// Uses the real FAA site and about 120 MB, so it runs only when asked:
///     TEST_RUNNER_FAA_LIVE=1 xcodebuild test … -only-testing:ATCTranscribeUITests/FAAChartFallbackUITests
final class FAAChartFallbackUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FAA_LIVE"] == "1", "downloads from the real FAA site")
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }
    private func scroll(_ app: XCUIApplication, to e: XCUIElement) {
        // By position, not `isHittable`: that query can fail the test outright on a label it finds no tap point for.
        let window = app.windows.firstMatch.frame
        let visible = window.insetBy(dx: 0, dy: window.height * 0.27)      // the settings sheet, less its title bar
        for _ in 0..<25 where !(e.exists && visible.contains(CGPoint(x: e.frame.midX, y: e.frame.midY))) {
            app.swipeUp(velocity: .slow)
        }
    }

    func testBuildsAChartFromTheFAAWhenTheServerIsGone() {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "--open-settings",
                                "--chart-server-down", "--entitlement", "performance"]
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        let link = el(app, "settings-cat-downloads")
        XCTAssertTrue(link.waitForExistence(timeout: 60)); link.tap()

        let build = el(app, "charts-build-faa")
        if build.waitForExistence(timeout: 30) {
            shot("1-offer")
            build.tap()
        }
        XCTAssertTrue(app.staticTexts["Charts are being made on this device"].waitForExistence(timeout: 60),
                      "tapping Build from the FAA must switch the chart list over")
        shot("2-active")

        let low = app.staticTexts["VFR sectional"]
        scroll(app, to: low); low.tap()
        let row = app.buttons["downloads-chart-Albuquerque_SEC"]
        scroll(app, to: row)
        XCTAssertTrue(row.exists, "the chart list must be complete with no server")
        row.tap()
        // The download button gives way to a spinner, then to "Up to date" once the pack is saved.
        XCTAssertTrue(app.buttons["Up to date"].firstMatch.waitForExistence(timeout: 300), "Albuquerque never finished building")
        shot("3-built")

        // Relaunch, still with no server: the chart must simply be there. Nothing is rebuilt.
        app.terminate(); app.launch()
        XCTAssertTrue(link.waitForExistence(timeout: 60)); link.tap()
        XCTAssertTrue(app.staticTexts["Charts are being made on this device"].waitForExistence(timeout: 60))
        scroll(app, to: low); low.tap()
        let saved = app.buttons["Up to date"].firstMatch          // the list is lazy: off-screen rows do not exist
        scroll(app, to: saved)
        XCTAssertTrue(saved.exists, "a built chart must survive a relaunch")
        XCTAssertFalse(row.exists, "a saved chart must not ask to be built again")
        shot("4-relaunched")
    }

    func testBuildsProceduresPlatesAndAirportsFromTheFAA() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "--open-settings",
                                "--chart-server-down", "--nav-behind", "--entitlement", "performance"]
        app.launch()
        let link = el(app, "settings-cat-downloads")
        XCTAssertTrue(link.waitForExistence(timeout: 60)); link.tap()
        let build = app.buttons["nav-build-faa"]
        scroll(app, to: build)
        try XCTSkipUnless(build.exists, "already built on this simulator: start from a clean install")
        shot("5-nav-offer"); build.tap()
        let done = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'restart to use'"))
        let all = expectation(for: NSPredicate(format: "count == 4"), evaluatedWith: done)
        wait(for: [all], timeout: 300)
        shot("6-nav-built")
        app.terminate(); app.launch()
        XCTAssertTrue(link.waitForExistence(timeout: 60)); link.tap()
        scroll(app, to: app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'downloaded'")).firstMatch)
        XCTAssertFalse(build.exists, "current data must not ask to be built again")
        for d in ["cifp", "apt", "procedures", "airspace"] {
            let line = app.descendants(matching: .any).matching(identifier: "downloads-nav-\(d)")
                .matching(NSPredicate(format: "label CONTAINS 'downloaded'")).firstMatch
            scroll(app, to: line)
            XCTAssertTrue(line.exists, "\(d) must be read from what was built")
        }
        shot("7-nav-relaunched")
    }
}
