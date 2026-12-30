import XCTest

/// MISSED, tapped the usual way with the plate menu closed. The room is shortest on a phone, so run it there too.
final class MissedQuestionUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }
    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    func testMissedAsksItsQuestionOnTheScreen() {
        for side in [UIDeviceOrientation.landscapeLeft, .portrait] {
            let app = XCUIApplication()
            app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "--start-tab", "map",
                                    "--preview-plate", "KBOS", "00058IL4R.PDF", "--plate-menu",
                                    "--hold-ownship", "42.25", "-71.08", "3000", "35", "120"]
            XCUIDevice.shared.orientation = side
            app.launch()
            let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
            if allow.waitForExistence(timeout: 4) { allow.tap() }
            let activate = app.buttons["plate-menu-activate"].firstMatch
            XCTAssertTrue(activate.waitForExistence(timeout: 60))
            activate.tap()
            let coded = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'activate-approach-'")).firstMatch
            if coded.waitForExistence(timeout: 5) { coded.tap() }
            let entry = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'activate-entry-'")).firstMatch
            XCTAssertTrue(entry.waitForExistence(timeout: 10))
            entry.tap()
            let missed = app.buttons["missed-approach"]
            XCTAssertTrue(missed.waitForExistence(timeout: 10))
            missed.tap()
            let accept = app.buttons["Accept"]
            _ = accept.waitForExistence(timeout: 5)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "missed-question-\(side.rawValue)"; shot.lifetime = .keepAlways; add(shot)
            XCTAssertTrue(accept.exists && accept.isHittable, "MISSED did nothing visible: \(accept.exists ? accept.frame : .zero)")
            XCTAssertLessThan(accept.frame.maxY, app.buttons["tab-map"].frame.minY)
            accept.tap()
            XCTAssertTrue(missed.waitForNonExistence(timeout: 5), "going missed ends the approach")
            app.terminate()
        }
    }
}
