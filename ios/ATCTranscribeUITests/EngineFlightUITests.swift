import XCTest

/// What the pilot sees of listening in flight, on whole pages: the switch, a notice over the map, why it came, and the list after landing.
///
/// `--demo-engine-flight` makes a flight out of made-up sound; the app's own watch judges it. Nothing listens and nothing makes a sound: the
/// simulator would use the Mac's microphone and speaker.
final class EngineFlightUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(UITestFeatures.engineRecorder, "only a test build listens in flight")
    }

    func testANoticeOverTheMap() {
        for theme in ["cockpit", "day", "night"] {
            let app = launch(["--start-tab", "map", "--demo-engine-flight", "stopped", "-atc.engineListener.flight", "notices", "-atc.theme", theme] + Self.inTheAir)
            let headline = el(app, "engine-notice-headline")
            XCTAssertTrue(headline.waitForExistence(timeout: 90), "no notice")
            XCTAssertEqual(headline.label, "Engine sound has changed")
            XCTAssertTrue(el(app, "engine-notice-detail").label.hasPrefix("Check carburetor heat, throttle and gauges."), el(app, "engine-notice-detail").label)
            shot("\(theme)-1-notice")
            el(app, "engine-notice-why").tap()
            let todo = el(app, "engine-moment-do")
            XCTAssertTrue(todo.waitForExistence(timeout: 10), "the page did not open")
            XCTAssertTrue(todo.label.contains("Fly first"), todo.label)
            shot("\(theme)-2-page")
            app.swipeUp(); shot("\(theme)-3-page-middle")
            app.swipeUp(); shot("\(theme)-4-page-bottom")
            XCTAssertTrue(el(app, "engine-moment-can-be").label.contains("does not mean that the engine is fine"))
            el(app, "engine-page-done").tap()
            XCTAssertTrue(headline.waitForExistence(timeout: 5), "reading the page does not put the notice away")
            el(app, "engine-notice-ok").tap()
            XCTAssertTrue(headline.waitForNonExistence(timeout: 5))
        }
    }

    func testTheOtherNotices() {
        for (fault, words) in [("misses", "RPM is less steady than before"), ("slips", "RPM has been slipping"),
                               ("dips", "RPM drops and comes back")] {
            let app = launch(["--start-tab", "map", "--demo-engine-flight", fault, "-atc.engineListener.flight", "notices"] + Self.inTheAir)
            let headline = el(app, "engine-notice-headline")
            XCTAssertTrue(headline.waitForExistence(timeout: 90), "no notice: \(fault)")
            XCTAssertEqual(headline.label, words)
            el(app, "engine-notice-why").tap()
            XCTAssertTrue(el(app, "engine-moment-do").waitForExistence(timeout: 10))
            shot("\(fault)-page")
            app.swipeUp(); shot("\(fault)-page-bottom")
            if fault == "misses" { readAPicture(app) }             // the longest page
            el(app, "engine-page-done").tap()
            el(app, "engine-notice-mute").tap()
            XCTAssertTrue(headline.waitForNonExistence(timeout: 5))
        }
    }

    /// A tap reads a picture, and a finger that starts on one scrolls the page all the same.
    private func readAPicture(_ app: XCUIApplication) {
        let picture = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'RPM: between'")).firstMatch
        scroll(app, to: picture)
        picture.tap()
        XCTAssertTrue((picture.value as? String ?? "").hasSuffix("after the start"), "a tap reads nothing: \(picture.value ?? "")")
        shot("picture-read")
        // Both ways: the page can be at one of its ends.
        let moved = [1.0, -1].map { way in
            let before = picture.frame.midY, finger = picture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            finger.press(forDuration: 0.1, thenDragTo: finger.withOffset(CGVector(dx: 0, dy: way * 160)), withVelocity: .slow, thenHoldForDuration: 0.1)
            return abs(picture.frame.midY - before)
        }
        XCTAssertGreaterThan(moved.max() ?? 0, 60, "a finger on a picture cannot scroll the page: \(moved)")
    }

    /// What to do is not the same for every engine, and nobody reads the wrong words.
    func testTheOtherEngines() {
        for (name, engine, fault, headline, first) in Self.otherEngines {
            let app = launch(["--start-tab", "map", "--demo-engine-flight", fault, "-atc.engineListener.flight", "notices"] + Self.inTheAir, engine)
            let said = el(app, "engine-notice-headline")
            XCTAssertTrue(said.waitForExistence(timeout: 90), "no notice: \(name)")
            XCTAssertEqual(said.label, headline)
            XCTAssertTrue(el(app, "engine-notice-detail").label.hasPrefix(first), el(app, "engine-notice-detail").label)
            shot("\(name)-1-notice")
            el(app, "engine-notice-why").tap()
            XCTAssertTrue(el(app, "engine-moment-do").waitForExistence(timeout: 10))
            shot("\(name)-2-page")
            app.swipeUp(); shot("\(name)-3-page-middle")
            app.swipeUp(); shot("\(name)-4-page-bottom")
            el(app, "engine-page-done").tap()
            el(app, "engine-notice-ok").tap()
            XCTAssertTrue(said.waitForNonExistence(timeout: 5))
        }
    }

    /// A full-screen page covers the main screen and its banner, so it has to show the notice itself: here the big route map.
    func testANoticeOverAFullScreenPage() {
        let app = launch(["--start-tab", "map", "--demo-engine-flight", "stopped", "-atc.engineListener.flight", "notices", "--open-route-map"] + Self.inTheAir)
        let todo = app.buttons.matching(identifier: "engine-notice-why")
        XCTAssertTrue(todo.firstMatch.waitForExistence(timeout: 90), "no notice")
        sleep(2)
        shot("over-the-route-map")
        // By its place on the screen, as a finger does it. The map has elements of its own behind the notice, and then XCTest calls nothing
        // there "hittable". A touch reaches only what is on top.
        guard let notice = todo.allElementsBoundByIndex.last else { return XCTFail("the notice has gone") }
        notice.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(el(app, "engine-moment-do").waitForExistence(timeout: 10), "the page covers the notice")
        XCTAssertFalse(app.buttons.matching(identifier: "engine-notice-ok").allElementsBoundByIndex.contains(where: \.isHittable),
                       "the page is about this notice, and does not show it twice")
    }

    /// The keyboard lies over the banner of the main screen, so the notice rides on it, and leaves in sight what is being typed. On a phone on
    /// its side little room is left.
    func testANoticeWhileTyping() {
        let app = launch(["--start-tab", "airports", "--demo-engine-flight", "stopped", "-atc.engineListener.flight", "notices"] + Self.inTheAir)
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue(el(app, "engine-notice-why").waitForExistence(timeout: 90), "no notice")
        let field = app.searchFields.firstMatch, keys = app.keyboards.firstMatch
        for (name, turned) in [("upright", UIDeviceOrientation.portrait), ("on-its-side", .landscapeLeft)] {
            XCUIDevice.shared.orientation = turned
            sleep(2)
            if !keys.exists { field.tap() }
            XCTAssertTrue(keys.waitForExistence(timeout: 10), "no keyboard")
            field.typeText("K")
            sleep(1)
            shot("typing-\(name)")
            let notice = app.descendants(matching: .any).matching(identifier: "engine-notice").allElementsBoundByIndex.min { $0.frame.minY < $1.frame.minY }
            guard let notice else { return XCTFail("the notice has gone") }
            XCTAssertLessThanOrEqual(notice.frame.maxY, keys.frame.minY + 1, "\(name): under the keyboard")
            XCTAssertGreaterThanOrEqual(notice.frame.minY, field.frame.maxY - 1, "\(name): over the words that are being typed")
        }
    }

    /// Settings cover the whole screen of a phone, and every page of them shows the notice.
    func testANoticeInSettings() {
        let app = launch(["--open-settings", "--demo-engine-flight", "stopped", "-atc.engineListener.flight", "notices"] + Self.inTheAir)
        openAircraft(app)
        let no = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don' AND label ENDSWITH 'Allow'")).firstMatch
        if no.waitForExistence(timeout: 15) { no.tap() }
        XCTAssertTrue(el(app, "engine-notice-headline").waitForExistence(timeout: 90), "no notice")
        shot("settings-1-aircraft")
        el(app, "aircraft-hangar-row").tap()
        let engine = el(app, "aircraft-propeller")
        XCTAssertTrue(el(app, "aircraft-save").waitForExistence(timeout: 10), "the form did not open")
        shot("settings-2-form")
        scroll(app, to: engine)
        shot("settings-3-engine")
        // The pages behind the form have the same button.
        guard let todo = app.buttons.matching(identifier: "engine-notice-why").allElementsBoundByIndex.first(where: \.isHittable) else {
            return XCTFail("the form covers the notice")
        }
        todo.tap()
        XCTAssertTrue(el(app, "engine-moment-do").waitForExistence(timeout: 10), "the page does not open over the form")
    }

    /// Who counts on the warnings must not take silence for good news.
    func testNobodyListens() {
        for (fault, words) in [("deaf", "Not listening to the engine"), ("unheard", "Cannot hear the engine")] {
            let app = launch(["--start-tab", "map", "--demo-engine-flight", fault, "-atc.engineListener.flight", "notices"] + Self.inTheAir)
            let headline = el(app, "engine-notice-headline")
            XCTAssertTrue(headline.waitForExistence(timeout: 90), "no banner")
            XCTAssertEqual(headline.label, words)
            XCTAssertFalse(el(app, "engine-notice-why").exists, "nothing was heard")
            shot(fault)
            el(app, "engine-notice-ok").tap()
            XCTAssertTrue(headline.waitForNonExistence(timeout: 5))
        }
    }

    /// Who does not want to be told in flight sees nothing before the landing.
    func testTheListAfterLanding() {
        let quiet = launch(["--start-tab", "map", "--demo-engine-flight", "stopped", "-atc.engineListener.flight", "list"] + Self.inTheAir)
        XCTAssertTrue(quiet.buttons["record-button"].waitForExistence(timeout: 90))
        sleep(2)
        XCTAssertFalse(el(quiet, "engine-notice").exists, "a notice although only the list was asked for")
        quiet.terminate()

        let app = launch(["--start-tab", "map", "--demo-engine-flight", "stopped", "landed", "-atc.engineListener.flight", "list"])
        let headline = el(app, "engine-notice-headline")
        XCTAssertTrue(headline.waitForExistence(timeout: 90), "no list after landing")
        XCTAssertTrue(headline.label.contains("noticed about the engine in flight"), headline.label)
        shot("landed-1-banner")
        el(app, "engine-notice-show").tap()
        XCTAssertTrue(el(app, "engine-flight-coverage").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons.matching(identifier: "engine-notice-show").allElementsBoundByIndex.contains(where: \.isHittable), "an older flight is announced on this one's page")
        shot("landed-2-report")
        let row = el(app, "engine-moment-open")
        XCTAssertTrue(row.exists); row.tap()
        XCTAssertTrue(el(app, "engine-moment-heard").waitForExistence(timeout: 5))
        shot("landed-3-moment")
        app.navigationBars.buttons.firstMatch.tap()
        el(app, "engine-page-done").tap()
        // Each launch before this one left a flight that was cut off, and they come one after the other.
        for _ in 0..<22 where headline.waitForExistence(timeout: 2) { el(app, "engine-notice-ok").tap() }
        XCTAssertFalse(headline.exists)
    }

    func testTheSwitchAndTheFlights() {
        let app = launch(["--open-settings", "--demo-engine-flight", "healthy", "landed", "-atc.engineListener.flight", "list"])
        openAircraft(app)
        let no = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don' AND label ENDSWITH 'Allow'")).firstMatch
        XCTAssertTrue(no.waitForExistence(timeout: 15), "the microphone is asked for on the ground, and not in the first climb"); no.tap()
        let warn = el(app, "engine-flight-notices"), list = el(app, "engine-flight-list")
        scroll(app, to: warn)
        XCTAssertTrue(list.isSelected && !warn.isSelected)
        shot("card-1")
        warn.tap()
        XCTAssertTrue(warn.isSelected)
        let settings = el(app, "engine-flight-microphone")
        XCTAssertTrue(settings.waitForExistence(timeout: 5), "whoever refused the microphone finds the way back")
        XCTAssertTrue(el(app, "engine-flight-stage").label.contains("not allowed to use the microphone"), el(app, "engine-flight-stage").label)
        shot("card-2-refused")
        let flights = el(app, "engine-flights-open")
        scroll(app, to: flights); flights.tap()
        let first = el(app, "engine-flight-open")
        XCTAssertTrue(first.waitForExistence(timeout: 5), "the flight is not in the list")
        shot("flights-1")
        first.tap()
        XCTAssertTrue(app.staticTexts["Nothing noticed. That does not mean that the engine is fine."].waitForExistence(timeout: 5))
        shot("flights-2-nothing")
        let delete = el(app, "engine-flight-delete")
        scroll(app, to: delete); delete.tap()
        app.alerts.buttons["Delete"].tap()
        XCTAssertTrue(delete.waitForNonExistence(timeout: 5))
        shot("flights-3-deleted")
    }

    // MARK: helpers

    private static let lycoming: [String: Any] = ["engineCount": 1, "cylinders": 4, "propBlades": 2, "gearRatio": 1, "rpmMin": 600, "rpmMax": 2_700,
                                                  "propeller": "fixed pitch", "induction": "carbureted"]
    private static let injected: [String: Any] = ["propBlades": 3, "propeller": "constant speed", "induction": "injected"]
    private static let otherEngines: [(name: String, engine: [String: Any], fault: String, headline: String, first: String)] = [
        ("six", lycoming.merging(injected) { $1 }.merging(["cylinders": 6]) { $1 }, "dips", "RPM swings up and down", "Check throttle and gauges."),
        ("diesel", lycoming.merging(injected) { $1 }.merging(["rpmMax": 2_300, "ignition": "none (diesel)"]) { $1 }, "stopped", "Engine sound has changed",
         "Check power and gauges."),
    ]
    private static let inTheAir = ["--hold-ownship", "32.9", "-97.0", "4500", "270", "112"]

    /// The aircraft comes as a launch argument, so nothing that is saved on the simulator is changed or read.
    private func launch(_ arguments: [String], _ engine: [String: Any] = lycoming) -> XCUIApplication {
        let airplane: [String: Any] = ["id": "00000000-0000-0000-0000-000000000001", "callsign": "N172SP", "type": "C172", "powerplant": engine]
        let app = XCUIApplication(), data = (try? JSONSerialization.data(withJSONObject: [airplane])) ?? Data()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "-atc.flightPlan", "", "-atc.bar.plan", "NO",
                                "-atc.aircraftProfiles", "<" + data.map { String(format: "%02x", $0) }.joined() + ">"] + arguments
        app.resetAuthorizationStatus(for: .microphone)
        app.launch()
        let allow = springboard.buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        return app
    }

    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    private func openAircraft(_ app: XCUIApplication) {
        let page = el(app, "settings-cat-aircraft")
        XCTAssertTrue(page.waitForExistence(timeout: 90), "Settings did not open"); page.tap()
        XCTAssertTrue(el(app, "aircraft-hangar-add").waitForExistence(timeout: 15), "the aircraft page did not open")
    }

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    /// By position, not `isHittable`.
    private func scroll(_ app: XCUIApplication, to e: XCUIElement) {
        let window = app.windows.firstMatch.frame, visible = window.insetBy(dx: 0, dy: window.height * 0.27)
        var last: CGRect?
        for _ in 0..<14 {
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
