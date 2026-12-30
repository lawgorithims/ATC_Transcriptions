import XCTest

/// Is the filed flight packed? Driven through the notice over the tab bar and the Flight Bag it opens.
///
/// Packing by itself is switched off, so nothing large is downloaded; the plan still needs charts and plates.
/// `--chart-server-down` is not used: with no chart list the answer would only ever be "could not be checked".
final class FlightPackUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }
    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "--reset-download-settings",
                                "-atc.autoPackBag", "NO", "-atc.flightPackNoticeDismissed", "none"] + extra
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        return app
    }

    func testTheNoticeOpensTheFlightBagWhichSaysHowTheFlightStands() {
        let app = launch(["--demo-flightplan", "--no-charts-yet"])
        let open = el(app, "flight-pack-open")
        XCTAssertTrue(open.waitForExistence(timeout: 90), "a flight that is not packed must say so without being asked")
        XCTAssertFalse(app.alerts.firstMatch.exists, "the offer of every chart must stay out of UI tests")
        shot("1-notice")
        open.tap()
        let status = el(app, "flightbag-status")
        XCTAssertTrue(status.waitForExistence(timeout: 20))
        XCTAssertEqual(status.label, "Not packed yet")
        XCTAssertTrue(el(app, "flightbag-pack").exists)
        XCTAssertTrue(el(app, "flightbag-plates").label.contains("of"))
        shot("2-flight-bag")
        app.buttons["Done"].firstMatch.tap()

        let dismiss = el(app, "flight-pack-dismiss")
        XCTAssertTrue(dismiss.waitForExistence(timeout: 10)); dismiss.tap()
        XCTAssertTrue(open.waitForNonExistence(timeout: 5), "dismissed stays dismissed")
    }

    func testDownloadsStartsWithTheWholeSet() {
        let app = launch(["--open-settings"])
        let link = el(app, "settings-cat-downloads")
        XCTAssertTrue(link.waitForExistence(timeout: 60)); link.tap()
        XCTAssertTrue(app.staticTexts["All US charts"].waitForExistence(timeout: 30)
                      || app.staticTexts["ALL US CHARTS"].exists)
        XCTAssertTrue(el(app, "downloads-full-set").waitForExistence(timeout: 60), "no chart list, or no row")
        shot("3-downloads")
    }

    func testTheWholeSetIsOfferedOnceAndNotNowIsRemembered() throws {
        let app = launch(["--no-charts-yet", "--offer-full-charts", "-atc.fullChartsOffered", "NO"])
        let alert = app.alerts["Download every US chart?"]
        try XCTSkipUnless(alert.waitForExistence(timeout: 60), "the chart server is unreachable")
        Thread.sleep(forTimeInterval: 1)
        shot("4-offer")
        alert.buttons["Not now"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        app.terminate()
        app.launchArguments = ["-atc.onboardingDismissed", "YES", "--no-charts-yet", "--offer-full-charts", "-atc.autoPackBag", "NO"]
        app.launch()
        XCTAssertFalse(alert.waitForExistence(timeout: 30), "answered already")
    }
}
