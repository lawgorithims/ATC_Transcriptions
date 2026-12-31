import XCTest

/// Drives the map's manual camera controls (the semi-transparent + / − / center-on-aircraft bar) and the
/// redesigned two-column layers panel in the Simulator. The zoom/center buttons double as stable tap
/// targets so future map UI tests can frame the chart deterministically (pan/zoom before asserting).
final class MapControlsUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    private func launchMap() -> XCUIApplication {
        let app = XCUIApplication()
        // Land on the Map tab, framed over Boston with no filed route (free-pan), gate skipped.
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--start-tab", "map", "--chart-center", "42.36,-71.0"]
        app.launch()
        return app
    }

    private func snap(_ app: XCUIApplication, _ name: String) {
        let s = XCTAttachment(screenshot: app.screenshot()); s.name = name; s.lifetime = .keepAlways; add(s)
    }

    // 1. The zoom-in / zoom-out / center-on-aircraft controls exist, are hittable, and drive the camera
    //    without wedging the app.
    func testZoomAndCenterControls() {
        let app = launchMap()
        let zin = app.buttons["map-zoom-in"]
        XCTAssertTrue(zin.waitForExistence(timeout: 25), "zoom-in control missing on the map")
        XCTAssertTrue(zin.isHittable, "zoom-in control not hittable")
        let zout = app.buttons["map-zoom-out"]
        let center = app.buttons["map-center-ownship"]
        XCTAssertTrue(zout.exists, "zoom-out control missing")
        XCTAssertTrue(center.exists, "center-on-aircraft control missing")
        snap(app, "01-zoom-controls")
        // Drive the camera in both directions + recenter — each tap animates the map region.
        zin.tap(); zin.tap(); zout.tap(); center.tap()
        // The app stays healthy (the always-present Settings icon survives).
        XCTAssertTrue(app.buttons["settings-button"].waitForExistence(timeout: 6), "app unhealthy after driving the camera")
        snap(app, "02-after-zoom")
    }

    // 1b. The north lock: locked at first, so two fingers cannot turn the chart. Unlocked, they can, a tap still finds what
    //     is under it, and the turn outlasts a look at another tab. Locked again, the chart goes back to north up.
    func testNorthLockAndATapOnATurnedChart() {
        let app = XCUIApplication()
        // The airplane stands on the KBOS symbol. A launch argument for the lock would hide what the button saves, so it is set with the button.
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--start-tab", "map", "--chart-layer", "vfr", "--reset-widgets",
                                "--hold-ownship", "42.36197", "-71.0079", "3500"]
        app.launch()
        let lock = app.buttons["map-north-lock"], map = app.windows.firstMatch
        func turn() -> Int? { (lock.value as? String).flatMap { v in v == "North up" ? 0 : Int(v.filter(\.isNumber)) } }
        XCTAssertTrue(lock.waitForExistence(timeout: 25), "no north lock beside the zoom buttons")
        sleep(6)
        if lock.label.contains("unlocked") { lock.tap(); sleep(2) }
        map.rotate(.pi / 3, withVelocity: 1.5); sleep(3)
        XCTAssertEqual(turn(), 0, "a locked chart was turned: \(String(describing: lock.value))")
        snap(app, "10-locked")

        // An earlier test can have left a flight plan, and then the map opens on that and not on Boston.
        app.buttons["map-center-ownship"].tap(); sleep(3)
        lock.tap()
        XCTAssertTrue(lock.label.contains("unlocked"), "the button did not unlock: \(lock.label)")
        map.rotate(.pi / 3, withVelocity: 1.5); sleep(4)
        let turned = turn() ?? 0
        XCTAssertGreaterThan(min(turned, 360 - turned), 15, "an unlocked chart did not turn: \(String(describing: lock.value))")
        snap(app, "11-turned")

        // Another tab and back.
        app.buttons["tab-plates"].tap(); sleep(2); app.buttons["tab-map"].tap()
        XCTAssertTrue(lock.waitForExistence(timeout: 20)); sleep(6)
        XCTAssertEqual(Double(turn() ?? 0), Double(turned), accuracy: 2, "the turn was lost behind another tab")
        snap(app, "12-turned-after-another-tab")

        // Centered again, near zoom 11, where taps on the globe used to land beside what is drawn. 20 points off the middle
        // is within a fingertip. Only the airport itself counts: "BOSTON CLASS B" is under every place on this screen.
        app.buttons["map-center-ownship"].tap(); sleep(4)
        let kbos = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'KBOS'")).firstMatch
        XCTAssertFalse(kbos.exists, "KBOS is written on the screen before the tap")
        let engine = app.descendants(matching: .any)["map-engine-maplibre"].firstMatch
        XCTAssertTrue(engine.exists)
        engine.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 14, dy: 14)).tap()
        print("TAP map \(engine.frame) window \(map.frame)")
        XCTAssertTrue(kbos.waitForExistence(timeout: 10), "a tap on a turned chart missed the airport under it")
        snap(app, "13-tapped")
        app.terminate()

        app.launch()                                            // the choice is remembered; locking turns the chart back
        XCTAssertTrue(lock.waitForExistence(timeout: 25)); sleep(6)
        XCTAssertTrue(lock.label.contains("unlocked"), "the choice was forgotten")
        map.rotate(.pi / 3, withVelocity: 1.5); sleep(2)
        XCTAssertNotEqual(turn(), 0)
        lock.tap(); app.buttons["map-zoom-in"].tap(); sleep(4)  // a zoom right after the lock used to stop the turn back
        XCTAssertTrue(lock.label.contains("locked north-up"))
        XCTAssertEqual(turn(), 0, "locked, but still turned: \(String(describing: lock.value))")
        snap(app, "14-locked-again")
    }

    // 2. The layers menu is a two-column panel: Column A = base maps (selectable rows), Column B = overlay +
    //    control toggles (incl. the zoom-controls switch). Verify both columns render and the toggle flips.
    func testLayersMenuTwoColumnPanel() throws {
        let app = launchMap()
        // MapLayersPanel is a fixed two-column HStack (column A pinned at 190pt) presented in a
        // .popover. At compact width SwiftUI adapts that popover into a sheet and column B — the
        // overlay/control toggles this test drives — is squeezed to the point of being undrivable.
        try UITestLayout.requireRegularWidth(app, "The two-column layers panel")
        XCTAssertTrue(app.buttons["map-zoom-in"].waitForExistence(timeout: 25), "map did not come up")
        let menu = app.buttons["map-layers-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 6), "layers menu button missing")
        menu.tap()

        // Column A — base map rows.
        XCTAssertTrue(app.buttons["base-sectional"].waitForExistence(timeout: 6), "base-map column (A) missing")
        XCTAssertTrue(app.buttons["base-ifrLow"].exists, "IFR-low base row missing")
        XCTAssertTrue(app.buttons["base-satellite"].exists, "Satellite base row missing")
        // Column B — overlay + control toggles.
        XCTAssertTrue(app.switches["layer-nearby"].exists, "overlay toggles (column B) missing")
        XCTAssertTrue(app.switches["layer-radar"].exists, "radar overlay toggle missing")
        let zoomToggle = app.switches["layer-zoom-controls"]
        XCTAssertTrue(zoomToggle.exists, "zoom-controls toggle missing from the panel")
        snap(app, "03-layers-panel")

        // The zoom-controls toggle flips (UI-test state persists across runs, so assert a change, not a value).
        // ⚠️ A PLAIN .tap() ON PURPOSE HERE, unlike the winds-aloft row in WindOverlayUITests.
        // UITestToggle.flip taps at 0.9 of the ROW width, which on this row lands outside the
        // popover and dismisses it — the next lookup then fails with "No matches found for
        // Descendants matching type Switch", which reads as a missing control and is not one.
        // This row centre has been reliable on iPad across every run; the row that actually
        // dropped taps was layer-wind, and only that one was changed.
        let before = zoomToggle.value as? String
        zoomToggle.tap()
        XCTAssertNotEqual(zoomToggle.value as? String, before, "zoom-controls toggle did not change state")
        zoomToggle.tap()   // restore for test hygiene
        XCTAssertEqual(zoomToggle.value as? String, before, "zoom-controls toggle did not restore")
    }
}
