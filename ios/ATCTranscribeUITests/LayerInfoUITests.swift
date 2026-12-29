import XCTest

/// The thunderstorm alert's explanation sits behind an ⓘ beside its title instead of always under the
/// switch: one tap shows it, a second hides it, and the switch itself is untouched either way.
final class LayerInfoUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    func testThunderstormInfoButtonShowsAndHidesItsNote() {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--start-tab", "map",
                                "--chart-center", "32.9,-97.0"]
        app.launch()
        XCTAssertTrue(app.buttons["map-zoom-in"].waitForExistence(timeout: 30), "map did not come up")

        app.buttons["map-layers-menu"].tap()
        let info = app.buttons["layers-convective-info"]
        XCTAssertTrue(info.waitForExistence(timeout: 8), "no ⓘ beside Thunderstorm alert")
        if !info.isHittable { app.swipeUp() }
        let toggle = app.switches["layer-convective"]
        let before = toggle.value as? String

        XCTAssertFalse(element(app, "layers-convective-note").exists, "the note starts hidden")
        info.tap()
        XCTAssertTrue(element(app, "layers-convective-note").waitForExistence(timeout: 3),
                      "tapping ⓘ shows the explanation")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "convective-info-open"
        shot.lifetime = .keepAlways; add(shot)
        info.tap()
        XCTAssertFalse(element(app, "layers-convective-note").waitForExistence(timeout: 1),
                       "a second tap hides it")
        XCTAssertEqual(toggle.value as? String, before, "the ⓘ never flips the alert itself")
    }
}
