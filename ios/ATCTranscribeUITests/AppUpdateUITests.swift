import XCTest

/// The mark that says a newer Obelisk is out: on the logo on an iPad, on the Settings gear on an iPhone.
final class AppUpdateUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "--start-tab", "map"] + extra
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        XCTAssertTrue(app.buttons["settings-button"].waitForExistence(timeout: 60))
        return app
    }
    private func snap(_ name: String) {
        let s = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); s.name = name; s.lifetime = .keepAlways; add(s)
    }

    func testTheMarkLeadsToTheUpdate() {
        let app = launch(["--force-app-update"])
        let gear = app.buttons["settings-button"], logo = app.buttons["app-update-button"]
        snap("update-mark")
        XCTAssertEqual(gear.value as? String, "Update available")
        XCTAssertTrue(app.windows.firstMatch.frame.insetBy(dx: -1, dy: -1).contains(gear.frame))
        if logo.exists {
            logo.tap()
            XCTAssertTrue(app.buttons["app-update-open"].waitForExistence(timeout: 10))
            snap("update-card")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        }
        gear.tap()
        XCTAssertTrue(app.buttons["app-update-open"].waitForExistence(timeout: 10), "and at the top of Settings")
        XCTAssertTrue(app.staticTexts["Update available"].exists)
        snap("update-settings")
    }

    func testWithoutAnUpdateThereIsNoMark() {
        let app = launch([])
        XCTAssertFalse(app.buttons["app-update-button"].exists)
        XCTAssertNotEqual(app.buttons["settings-button"].value as? String, "Update available")
    }
}
