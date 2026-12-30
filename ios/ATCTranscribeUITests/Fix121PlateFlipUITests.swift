import XCTest

/// Overlay on map after a flip sends the chart ON SCREEN. Downloads two public FAA plates.
final class Fix121PlateFlipUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    private func open(_ airport: String, _ pdf: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "--preview-plate-full", airport, pdf]
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 5) { allow.tap() }
        return app
    }

    func testTheFlippedDiagramIsTheChartThatGoesOnTheMap() {
        let app = open("KBOS", "00058IL4R.PDF")
        let overlay = app.buttons["plate-overlay-map"]
        XCTAssertTrue(overlay.waitForExistence(timeout: 60), "the approach plate never loaded")
        add(XCTAttachment(screenshot: app.screenshot()))
        app.buttons["plate-flip"].tap()
        XCTAssertTrue(app.navigationBars.staticTexts["AIRPORT DIAGRAM"].waitForExistence(timeout: 20))
        XCTAssertTrue(overlay.waitForExistence(timeout: 60), "the diagram never loaded")
        overlay.tap()
        let strip = app.buttons["plate-strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 20))
        add(XCTAttachment(screenshot: app.screenshot()))
        XCTAssertTrue(strip.label.contains("AIRPORT DIAGRAM"), strip.label)
    }

    /// A field with an approach with a map position and a diagram without one.
    func testADiagramWithNoPositionSaysSo() {
        let app = open("2R2", "10352R18.PDF")
        let overlay = app.buttons["plate-overlay-map"]
        XCTAssertTrue(overlay.waitForExistence(timeout: 60), "the approach plate never loaded")
        app.buttons["plate-flip"].tap()
        XCTAssertTrue(app.navigationBars.staticTexts["AIRPORT DIAGRAM"].waitForExistence(timeout: 20))
        XCTAssertTrue(overlay.waitForExistence(timeout: 60), "the diagram never loaded")
        overlay.tap()
        XCTAssertTrue(app.alerts["Cannot overlay this chart"].waitForExistence(timeout: 10))
        add(XCTAttachment(screenshot: app.screenshot()))
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(app.navigationBars.staticTexts["AIRPORT DIAGRAM"].exists, "still on the chart")
    }
}
