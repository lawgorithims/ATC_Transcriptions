import XCTest

/// The ways to the engine listener's screens, and the page with the test runs. A build without the listener has none of them:
/// the first test is for that build, and the others are for a test build (`ios/docs/ENGINE_TEST.md`).
///
/// No test may listen: a simulator hears with the Mac's microphone. The permission is taken back before each launch and refused.
final class EngineTestUITests: XCTestCase {

    override func setUpWithError() throws { continueAfterFailure = false }

    func testABuildWithoutTheListenerShowsNothingOfIt() throws {
        try XCTSkipIf(UITestFeatures.engineListener, "this build has it")
        let app = launch([Self.lycoming], ["--open-settings"])
        openAircraft(app)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'N172SP'")).firstMatch.waitForExistence(timeout: 10),
                      "with no aircraft there would be nothing to find")
        for id in ["engine-sound-open", "engine-sound-magcheck", "engine-test-open"] { XCTAssertFalse(el(app, id).exists, id) }
        let words = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'engine sound' OR label CONTAINS[c] 'microphone'"))
        XCTAssertEqual(words.count, 0)
    }

    /// At the run-up area the way through Settings is too long.
    func testTheMagCheckAndTheTestOpenFromTheFlightPlanBar() throws {
        try XCTSkipUnless(UITestFeatures.engineRecorder, "this build has no test runs")
        let app = launch([Self.lycoming, Self.jet], ["--start-tab", "map"] + Self.planBar)
        let menu = el(app, "plan-aircraft")
        XCTAssertTrue(menu.waitForExistence(timeout: 60), "no aircraft in the flight-plan bar"); menu.tap()
        let pick = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'JET'")).firstMatch
        XCTAssertTrue(pick.waitForExistence(timeout: 5)); pick.tap()
        menu.tap()
        XCTAssertTrue(el(app, "aircraft-edit-selected").waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "aircraft-magcheck").exists, "a jet has no mags, and nobody described its engine")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'N172SP'")).firstMatch.tap()
        menu.tap()
        let check = el(app, "aircraft-magcheck")
        XCTAssertTrue(check.waitForExistence(timeout: 5), "no mag check for the filed airplane"); check.tap()
        refuseTheMicrophone(app)
        XCTAssertTrue(el(app, "magcheck-both").waitForExistence(timeout: 10), "the mag check did not open")
        XCTAssertTrue(el(app, "engine-recording-bar").label.hasPrefix("Not recorded."), "only the test runs are")
        XCTAssertEqual(el(app, "magcheck-microphone").label, "Open the Settings app", "whoever refused the microphone finds the way back")
        shot("magcheck-from-the-bar")
        // The sound page covers the check, which goes on.
        el(app, "magcheck-both").tap()
        el(app, "magcheck-sound").tap()
        let sentence = el(app, "sound-magcheck")
        XCTAssertTrue(sentence.waitForExistence(timeout: 5), "nobody says what the check waits for")
        XCTAssertTrue(sentence.label.hasPrefix("Mag check: "), sentence.label)
        shot("sound-during-a-magcheck")
        el(app, "sound-magcheck-back").tap()
        XCTAssertTrue(el(app, "magcheck-both").waitForExistence(timeout: 5), "no way back to the buttons")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5)); menu.tap()
        let test = el(app, "aircraft-engine-test")
        XCTAssertTrue(test.waitForExistence(timeout: 5), "no way to the test runs"); test.tap()
        XCTAssertTrue(el(app, "engine-test-device").waitForExistence(timeout: 10), "the test page did not open")
        XCTAssertTrue(app.staticTexts["4 cylinders, 2 blades, direct drive, redline 2700 RPM"].exists, "the filed airplane is the first choice")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "the map is not back")
    }

    /// Between two runs the engine cools with this page open, and it covers the map with its banner.
    func testTheStormBannerIsOnTheTestPage() throws {
        try XCTSkipUnless(UITestFeatures.engineRecorder, "this build has no test runs")
        let app = launch([Self.lycoming], ["--start-tab", "map", "--demo-storms", "--hold-ownship", "42.5", "-77.0", "39000", "270", "300"] + Self.planBar)
        let banner = app.buttons.matching(identifier: "convective-dismiss")
        XCTAssertTrue(banner.firstMatch.waitForExistence(timeout: 60), "no storm to test with")
        let menu = el(app, "plan-aircraft")
        XCTAssertTrue(menu.waitForExistence(timeout: 10), "no aircraft in the flight-plan bar"); menu.tap()
        let test = el(app, "aircraft-engine-test")
        XCTAssertTrue(test.waitForExistence(timeout: 5)); test.tap()
        XCTAssertTrue(el(app, "engine-test-device").waitForExistence(timeout: 10), "the test page did not open")
        shot("storm-on-the-test-page")
        XCTAssertEqual(banner.allElementsBoundByIndex.filter(\.isHittable).count, 1)      // the map keeps its own below
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "the map is not back")
    }

    func testTheRunsOfTheDay() throws {
        try XCTSkipUnless(UITestFeatures.engineRecorder, "this build has no test runs")
        let app = launch([Self.lycoming, Self.twin, Self.jet], ["--open-settings"])
        openAircraft(app)
        let open = el(app, "engine-test-open")
        scroll(app, to: open); open.tap()
        XCTAssertTrue(el(app, "engine-test-device").waitForExistence(timeout: 10), "the page did not open")
        // Two airplanes with an engine, none of them filed: no guess.
        XCTAssertFalse(el(app, "engine-run-0").exists)
        shot("1-which-airplane")
        // iOS asks for the microphone here and not with the engine running. Whoever refused it finds the way back.
        let microphone = el(app, "engine-test-microphone")
        XCTAssertEqual(microphone.label, "Allow the microphone"); microphone.tap()
        refuseTheMicrophone(app)
        expectation(for: NSPredicate(format: "label == 'Open the Settings app'"), evaluatedWith: microphone)
        waitForExpectations(timeout: 5)
        // One without engine details is in the list too: who does not find the airplane takes another one, and every reading is wrong.
        choose("JET", app)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'JET has no engine details'")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(el(app, "engine-run-0").exists)
        choose("TWIN", app)
        XCTAssertTrue(app.staticTexts["2 engines, each 6 cylinders, 3 blades, direct drive, redline 2700 RPM"].waitForExistence(timeout: 5))
        shot("2-the-runs")

        // Its page says that it is recorded, and "Not now" records nothing.
        let home = el(app, "engine-run-0")
        scroll(app, to: home); home.tap()
        XCTAssertTrue(el(app, "engine-run-recorded").waitForExistence(timeout: 5), "nothing says that the run is recorded")
        XCTAssertTrue(el(app, "engine-run-airplane").label.hasPrefix("TWIN: 2 engines"), "with another airplane's numbers every reading is wrong")
        shot("3-a-run")
        el(app, "engine-run-cancel").tap()

        // The safety page comes once, before the first run with the engine on. This test may have run here before.
        let steady = el(app, "engine-run-1"), wasRead = el(app, "engine-run-safety").value as? String == "done"
        scroll(app, to: steady); steady.tap()
        if !wasRead {
            XCTAssertTrue(el(app, "engine-run-start").waitForExistence(timeout: 5))
            XCTAssertEqual(el(app, "engine-run-start").label, "I have read this")
            shot("4-safety")
            tapMain(app)
        }
        XCTAssertTrue(app.buttons["Start"].waitForExistence(timeout: 5))
        tapMain(app)
        XCTAssertTrue(el(app, "engine-run-reminder").waitForExistence(timeout: 10), "the engine screen did not open")
        XCTAssertTrue(el(app, "engine-recording-bar").waitForExistence(timeout: 5), "nothing says what is recorded")
        shot("5-running")
        app.buttons["Done"].firstMatch.tap()
        scroll(app, to: steady); steady.tap()
        XCTAssertTrue(app.buttons["Start"].waitForExistence(timeout: 5), "the safety page once is enough")
        el(app, "engine-run-cancel").tap()
        scroll(app, to: el(app, "engine-recordings-open"))
        shot("6-recordings")
    }

    // MARK: helpers

    private static let engine: [String: Any] = ["engineCount": 1, "cylinders": 4, "propBlades": 2, "gearRatio": 1, "rpmMin": 600, "rpmMax": 2_700]
    private static let lycoming: [String: Any] = ["callsign": "N172SP", "type": "C172", "powerplant": engine]
    private static let twin: [String: Any] = ["callsign": "TWIN", "type": "C310",
                                              "powerplant": engine.merging(["engineCount": 2, "cylinders": 6, "propBlades": 3]) { $1 }]
    private static let jet: [String: Any] = ["callsign": "JET", "type": "C510"]
    /// The flight-plan bar is open for this launch only. The app remembers a tap on its button, and the tests after this one would
    /// start with the bar over their map.
    private static let planBar = ["-atc.bar.plan", "YES"]

    /// The saved aircraft come as launch arguments, so nothing that is already on the simulator is changed or read. Nothing is filed:
    /// what an earlier test filed would be the first choice. And nobody listens in flight, or the aircraft page would ask for the microphone.
    private func launch(_ aircraft: [[String: Any]], _ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        let list = aircraft.enumerated().map { i, a in a.merging(["id": "00000000-0000-0000-0000-00000000000\(i + 1)"]) { $1 } }
        let data = (try? JSONSerialization.data(withJSONObject: list)) ?? Data()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "-atc.flightPlan", "", "-atc.engineListener.flight", "off",
                                "-atc.aircraftProfiles", "<" + data.map { String(format: "%02x", $0) }.joined() + ">"] + arguments
        app.resetAuthorizationStatus(for: .microphone)
        app.launch()
        let allow = springboard.buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        return app
    }

    private func choose(_ callsign: String, _ app: XCUIApplication) {
        el(app, "engine-test-choose").tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", callsign)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), callsign)
        row.tap()
    }

    /// It does nothing in the first second of its page.
    private func tapMain(_ app: XCUIApplication) {
        let main = el(app, "engine-run-start")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: main)
        waitForExpectations(timeout: 5)
        main.tap()
    }

    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    private func refuseTheMicrophone(_ app: XCUIApplication) {
        let no = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don' AND label ENDSWITH 'Allow'")).firstMatch
        XCTAssertTrue(no.waitForExistence(timeout: 15), "the app did not ask for the microphone")
        no.tap()
    }

    private func openAircraft(_ app: XCUIApplication) {
        let page = el(app, "settings-cat-aircraft")
        XCTAssertTrue(page.waitForExistence(timeout: 60), "Settings did not open"); page.tap()
        XCTAssertTrue(el(app, "aircraft-hangar-add").waitForExistence(timeout: 15), "the aircraft page did not open")
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    /// By position, not `isHittable`. Goes back up for a row that is above.
    private func scroll(_ app: XCUIApplication, to e: XCUIElement) {
        let window = app.windows.firstMatch.frame, visible = window.insetBy(dx: 0, dy: window.height * 0.27)
        var last: CGRect?
        for _ in 0..<12 {
            let frame = e.exists ? e.frame : nil
            if let frame, visible.contains(CGPoint(x: frame.midX, y: frame.midY)) || frame == last { return }     // there, or the end
            last = frame
            if let frame, frame.midY < visible.minY { app.swipeDown(velocity: .slow) } else { app.swipeUp(velocity: .slow) }
        }
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }
}
