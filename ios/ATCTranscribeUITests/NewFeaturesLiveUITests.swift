import Darwin
import XCTest

/// Everything a pilot can see that is new in builds 117 to 120, driven against the real FAA, eCFR, radar,
/// weather and chart servers. Nothing here signs in, and the only traffic is what the app fetches for any pilot.
///
/// Downloads about 250 MB and depends on today's weather, so it runs only when asked, on an iPad, in a Debug build
/// (`--hold-ownship` does not exist in Release):
///     TEST_RUNNER_LIVE_FEATURES=1 xcodebuild test … -only-testing:ATCTranscribeUITests/NewFeaturesLiveUITests
///
/// NOT COVERED: the notice in Downloads about plates saved under an earlier cycle. It needs an old plate file already
/// in the app's private folder, no launch argument puts one there, and a UI test cannot write there itself.
/// `PlateStore` finds it from the file names, so it belongs in a unit test.
final class NewFeaturesLiveUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LIVE_FEATURES"] == "1", "uses the real data services")
    }

    // MARK: - 1. The FAR/AIM

    func testReferenceDownloadsAndReads() {
        let app = launch(["--start-tab", "plates"])
        openLibrary(app)
        shot("1-01-library")
        downloadPart("91", app)
        shot("1-02-part-91-downloaded")
        downloadAIM(app)
        shot("1-03-aim-downloaded")

        // The AIM, at a paragraph that the December layout change had lost.
        let aim = el(app, "faraim-open-aim")
        scroll(app, to: aim); aim.tap()
        let textMode = app.buttons["Text"].firstMatch, pdfMode = app.buttons["PDF"].firstMatch
        XCTAssertTrue(textMode.waitForExistence(timeout: 30), "no Text and PDF switch")
        if !textMode.isSelected { textMode.tap() }
        el(app, "aim-contents").tap()
        type("5-4-9", into: searchField(app, "Find a paragraph"))
        let paragraph = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '5-4-9.'")).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 15), "the contents do not list 5-4-9")
        shot("1-04-aim-contents-5-4-9")
        paragraph.tap()
        assertTitle(app, begins: "5-4-9 ", "the Text view did not open at 5-4-9")
        shot("1-05-aim-text-5-4-9")

        pdfMode.tap()
        XCTAssertTrue(waitUntil(5) { pdfMode.isSelected }, "a tap on PDF was ignored")
        // The first switch reads the whole PDF to find where each paragraph is.
        assertTitle(app, begins: "5-4-9 ", timeout: 180, "the PDF did not open at the paragraph being read")
        shot("1-06-aim-pdf-5-4-9")
        textMode.tap()
        XCTAssertTrue(waitUntil(5) { textMode.isSelected }, "a tap on Text was ignored")
        assertTitle(app, begins: "5-4-9 ", "going back to Text lost the place")
        shot("1-07-aim-text-again")

        // Relaunch: what was downloaded must still be there. Then find a rule by its number.
        app.terminate(); app.launch()
        openLibrary(app)
        let part = el(app, "faraim-part-91")
        scroll(app, to: part)
        XCTAssertTrue(part.exists, "Part 91 did not survive a relaunch")
        part.tap()
        type("91.155", into: searchField(app, "Find in Part 91"))
        let section = el(app, "cfr-91.155")
        XCTAssertTrue(section.waitForExistence(timeout: 15), "Part 91 does not list 91.155")
        shot("1-08-find-91.155")
        section.tap()
        assertTitle(app, begins: "§ 91.155", "91.155 did not open")
        let body = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'statute mile'")).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 20), "the VFR weather minimums are not on the page")
        shot("1-09-section-91.155")
    }

    // MARK: - 2. Ask

    func testAskAnswers() {
        let app = launch(["--start-tab", "plates"])
        openLibrary(app)
        // The library list starts with the AIM, so this is on screen if it is on the device at all.
        let hasAIM = labelled(app, "faraim-open-aim", contains: "Text edition").waitForExistence(timeout: 3)
        downloadPart("61", app)
        downloadPart("91", app)
        app.buttons["Done"].firstMatch.tap()

        // Both checked against the stored text: these come first with or without the AIM and the other parts.
        ask("tailwheel endorsement", app)
        XCTAssertTrue(labelled(app, "assistant-hit-0", contains: "61.31(i)").waitForExistence(timeout: 120),
                      "the tailwheel rule is 61.31(i)")
        shot("2-01-tailwheel")
        el(app, "assistant-hit-0").tap()
        assertTitle(app, begins: "§ 61.31", "the first passage did not open its rule")
        shot("2-02-61.31-opened")

        app.terminate(); app.launch()                              // each question from a clean screen
        ask("91.155(b)", app)
        XCTAssertTrue(labelled(app, "assistant-hit-0", contains: "91.155(b)").waitForExistence(timeout: 120),
                      "a typed citation must come first")
        shot("2-03-91.155b")

        app.terminate(); app.launch()
        ask("What is 121.5 used for?", app)
        XCTAssertTrue(el(app, "assistant-hit-0").waitForExistence(timeout: 120), "no passages for 121.5")
        XCTAssertFalse(labelled(app, "assistant-hit-0", contains: "CFR 121.5").exists, "121.5 was read as a rule number")
        if hasAIM {      // the frequency is explained in the AIM; Parts 61 and 91 do not say what it is for
            let frequency = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'assistant-hit-' AND label CONTAINS '121.5'")).firstMatch
            XCTAssertTrue(frequency.waitForExistence(timeout: 5), "no passage mentions the frequency")
        }
        shot("2-04-121.5")
    }

    // MARK: - 3. Precipitation in the next hour

    func testPrecipitationLayerAndCard() throws {
        let app = launch(["--start-tab", "map"])
        try UITestLayout.requireRegularWidth(app, "The two-column layers panel")
        openLayers(app)
        // Stored on by default, and a launch argument cannot set it, so go off and on with the switch itself.
        let layer = app.switches["layer-rainnowcast"]
        XCTAssertTrue(layer.waitForExistence(timeout: 10), "no precipitation row in the layers panel")
        reveal(layer, app)
        if (layer.value as? String) == "1" { UITestToggle.flip(layer) }
        let note = el(app, "layers-rainnowcast-note")
        XCTAssertTrue(note.waitForNonExistence(timeout: 5), "the note stayed with the layer off")
        UITestToggle.flip(layer)
        XCTAssertTrue(note.waitForExistence(timeout: 5), "the layer is on without its note")
        shot("3-01-layer-on")
        app.terminate()

        // Outside the radar's area is covered by RainNowcastServiceTests: --preview-airport knows no airport there.
        let inside = precipitationHeadline("KATL")
        shot("3-02-KATL-weather")
        let known = ["precipitation", "radar"]                     // every forecast says one, every refusal the other
        XCTAssertTrue(known.contains { inside.localizedCaseInsensitiveContains($0) }, "not a forecast or a reason: \(inside)")
        XCTAssertFalse(inside.contains("contiguous US only"), "Atlanta is inside the covered area")
        XCTAssertFalse(inside.contains("Map layers"), "the card says the layer is off after it was turned on")
    }

    private func precipitationHeadline(_ airport: String) -> String {
        let app = openWeather(airport)
        // By its words: the section's identifier replaces the headline's own.
        let headline = app.staticTexts.matching(NSPredicate(format:
            "(label CONTAINS[c] 'precipitation' OR label CONTAINS[c] 'contiguous US' OR label CONTAINS[c] 'radar') "
            + "AND label != 'Precipitation, next hour' AND label != 'Reading the radar…' AND NOT label BEGINSWITH 'No clear echo' "
            + "AND NOT label CONTAINS 'NOAA'")).firstMatch
        XCTAssertTrue(dragUntil(app, headline, first: 90), "\(airport): the radar card never gave a headline")
        let text = headline.label
        app.terminate()
        return text
    }

    // MARK: - 4. Cold temperature airports

    /// Real plates and today's weather, so either answer can be right. It is checked against the METAR the app shows.
    /// Limits are the snowflake figures on the cycle 2613 plates; update them if the FAA changes them.
    func testColdTemperatureBanner() {
        checkColdTemperature(airport: "PACX", plate: "10154R2.PDF", limitC: -18, standIn: "PABT", step: 1)
        checkColdTemperature(airport: "KBZN", plate: "00059IYLY12.PDF", limitC: -21, standIn: "KBZN", step: 3)
    }

    private func checkColdTemperature(airport: String, plate: String, limitC: Int, standIn: String, step: Int) {
        // Asked of the weather service directly, so the app is checked against something other than itself.
        var raw = ""
        let answered = expectation(description: "METAR")
        URLSession.shared.dataTask(with: URL(string: "https://aviationweather.gov/api/data/metar?ids=\(airport),\(standIn)&format=raw")!) { d, _, _ in
            raw = d.flatMap { String(data: $0, encoding: .utf8) } ?? ""; answered.fulfill()
        }.resume()
        wait(for: [answered], timeout: 60)
        // The field's own report comes first, as in the app. Some of these fields report only now and then.
        let lines = raw.split(separator: "\n").map(String.init)
        let reporting = lines.contains { $0.contains(" \(airport) ") && Self.temperatureC($0) != nil } ? airport : standIn
        raw = lines.first { $0.contains(" \(reporting) ") } ?? ""
        let reported = Self.temperatureC(raw)
        print("COLD \(reporting): \(raw) -> \(reported.map(String.init) ?? "none")")

        let app = launch(["--preview-plate-full", airport, plate])
        XCTAssertTrue(app.buttons["Done"].firstMatch.waitForExistence(timeout: 40), "\(airport): the plate did not open")
        let loading = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Downloading plate'")).firstMatch
        XCTAssertTrue(loading.waitForNonExistence(timeout: 60), "\(airport): the plate never finished downloading")
        XCTAssertFalse(app.staticTexts["Plate not downloaded"].exists, "\(airport): the FAA did not send the plate")
        let banner = el(app, "plate-cold-temperature")
        let shown = banner.waitForExistence(timeout: 45)
        shot("4-0\(step + 1)-\(airport)-plate-\(shown ? "banner" : "no-banner")")

        guard shown else {
            // Silence means "warmer than the limit". An unknown temperature has to say so instead.
            guard let reported else { return XCTFail("\(airport): no banner, but there is no current temperature either") }
            XCTAssertGreaterThanOrEqual(reported, limitC, "\(airport): \(reported)°C is below \(limitC)°C with no banner")
            return
        }
        let label = banner.label
        XCTAssertTrue(label.contains("\(limitC)°C"), "\(airport): the banner does not give the published limit: \(label)")
        if label.contains("restriction in effect") {
            // One degree of slack: a new METAR can land between the two launches.
            if let reported { XCTAssertLessThanOrEqual(reported, limitC + 1, "\(airport): in effect at \(reported)°C") }
        } else {
            XCTAssertTrue(label.contains("Check the temperature before flying"), "\(airport): \(label)")
            XCTAssertNil(reported, "\(airport): the temperature is called unknown, but \(reporting) reports it")
        }
        banner.tap()                                               // folds, and must leave the plate usable
        shot("4-0\(step + 1)-\(airport)-plate-folded")
        XCTAssertTrue(app.buttons["Done"].firstMatch.exists)
    }

    /// "PABT 292253Z … M20/M23 …" → -20. nil when there is none, or the report is over two hours old, which is when
    /// the app stops using it.
    private static func temperatureC(_ metar: String) -> Int? {
        guard let time = metar.range(of: "\\d{6}Z", options: .regularExpression),
              let group = metar.range(of: "(?<= )M?\\d{2}/(M?\\d{2})?(?= |$)", options: .regularExpression) else { return nil }
        let digits = metar[time].compactMap(\.wholeNumberValue)
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let now = utc.dateComponents([.day, .hour, .minute], from: Date())
        var age = (now.hour! * 60 + now.minute!) - ((digits[2] * 10 + digits[3]) * 60 + digits[4] * 10 + digits[5])
        if now.day! != digits[0] * 10 + digits[1] { age += 24 * 60 }
        guard age < 120 else { return nil }
        let t = metar[group].prefix { $0 != "/" }
        return t.hasPrefix("M") ? Int(t.dropFirst()).map { -$0 } : Int(t)
    }

    // MARK: - 5. The aircraft icon

    func testAircraftIconPicker() {
        // No `-atc.map.ownshipIcon` argument: it would outrank the choice being tested.
        let styles = ["arrowhead", "disc", "highWing", "lowWing", "jet", "ring"]
        let app = launch(["--open-settings", "--start-tab", "map", "--hold-ownship", "32.9", "-97.0", "3500", "270", "110"])
        openAircraftSettings(app)
        let icon = { (s: String) in app.buttons["ownship-icon-\(s)"] }
        scroll(app, to: icon("ring"))
        for s in styles { XCTAssertTrue(icon(s).exists, "no \(s) icon to pick") }
        let selected = styles.filter { icon($0).isSelected }
        XCTAssertEqual(selected.count, 1, "exactly one icon is in use: \(selected)")
        shot("5-01-icons")
        let old = selected[0], new = old == "jet" ? "highWing" : "jet"

        icon(new).tap()
        XCTAssertTrue(waitUntil(5) { icon(new).isSelected && !icon(old).isSelected }, "tapping \(new) did not select it")
        shot("5-02-picked-\(new)")
        app.buttons["Done"].firstMatch.tap()
        centerMap(app)
        shot("5-03-map-\(new)")

        app.terminate(); app.launch()
        openAircraftSettings(app)
        scroll(app, to: icon("ring"))
        XCTAssertTrue(icon(new).isSelected, "\(new) was forgotten after a relaunch")
        shot("5-04-relaunched")
        icon(old).tap()                                            // leave it as it was
        XCTAssertTrue(waitUntil(5) { icon(old).isSelected })
    }

    // MARK: - 6. The aircraft editor

    /// Where the engine listener is not in the build, nothing may ask about it.
    func testAircraftEditorHasNoEngineCard() throws {
        try XCTSkipIf(UITestFeatures.engineListener, "this build has it: see EngineTestUITests")
        let app = launch(["--open-settings"])
        openAircraftSettings(app)
        for id in ["engine-sound-inflight", "engine-sound-open", "engine-sound-magcheck"] {
            XCTAssertFalse(el(app, id).exists, "\(id) is on the aircraft page")
        }
        // With no aircraft saved, the card would have no buttons to find.
        let card = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'engine sound' OR label CONTAINS[c] 'by ear'"))
        XCTAssertEqual(card.count, 0, "the aircraft page has an engine card")
        shot("6-01-hangar")
        let add = el(app, "aircraft-hangar-add")
        scroll(app, to: add); add.tap()

        // The editor is one plain stack, so every card exists whether or not it is on screen.
        XCTAssertTrue(el(app, "aircraft-fill-from-type").waitForExistence(timeout: 15), "the editor did not open")
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "placeholderValue CONTAINS 'e.g. 1250'")).firstMatch.exists,
                      "the last card is missing, so a missing engine card proves nothing")
        XCTAssertFalse(el(app, "aircraft-powerplant-toggle").exists, "the editor still asks about the engine")
        let engine = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'engine & prop' OR label CONTAINS[c] 'listener'"))
        XCTAssertEqual(engine.count, 0, "the editor still mentions the engine listener")
        shot("6-02-editor-top")
        app.swipeUp()
        shot("6-03-editor-middle")
        app.swipeUp()
        shot("6-04-editor-bottom")
        app.buttons["Cancel"].firstMatch.tap()                     // nothing is saved
    }

    // MARK: - 7. Recording

    func testRecordingSurvivesAStrayTap() {
        let app = launch(["--start-tab", "map", "--hold-ownship", "32.9", "-97.0", "3500", "270", "110"])
        let rec = app.buttons["record-button"]
        XCTAssertTrue(rec.waitForExistence(timeout: 30), "no REC button")
        clearUnfinishedRecording(app)
        let recording = { rec.exists && rec.label.hasPrefix("Recording") }
        XCTAssertEqual(rec.label, "Record flight")

        // Two taps faster than XCUITest can send them one at a time. The message proves the second one arrived.
        rec.doubleTap()
        XCTAssertTrue(labelled(app, "transient-message", contains: "Tap REC again").waitForExistence(timeout: 5),
                      "the second tap got no answer")
        XCTAssertTrue(recording(), "a second tap at once ended the recording")
        XCTAssertFalse(el(app, "logbook-save").exists, "a second tap at once opened the save sheet")
        shot("7-01-recording-after-double-tap")

        sleep(6)                                                   // long enough for a position to be recorded
        rec.tap()
        XCTAssertTrue(el(app, "save-flight-still-recording").waitForExistence(timeout: 10), "the sheet does not say it is still recording")
        shot("7-02-save-sheet")
        app.buttons["save-flight-close"].tap()
        XCTAssertTrue(el(app, "logbook-save").waitForNonExistence(timeout: 5), "the X did not close the sheet")
        XCTAssertTrue(waitUntil(5, recording), "closing the sheet with the X ended the recording")
        shot("7-03-still-recording")

        rec.tap()
        let discard = app.buttons["save-flight-discard"]
        XCTAssertTrue(discard.waitForExistence(timeout: 10)); discard.tap()
        let sure = app.alerts.buttons["Discard flight"]            // one tap no longer erases a flight
        XCTAssertTrue(sure.waitForExistence(timeout: 5)); sure.tap()
        XCTAssertTrue(waitUntil(10) { rec.exists && rec.label == "Record flight" }, "discarding did not stop the recording")
        shot("7-04-discarded")
    }

    /// A run that died part way leaves a flight waiting for an answer, and REC refuses to start until it gets one.
    private func clearUnfinishedRecording(_ app: XCUIApplication) {
        let discard = app.buttons["save-flight-discard"]
        let save = app.buttons["recovered-recording-save"]
        if !discard.exists, save.waitForExistence(timeout: 3) { save.tap() }
        guard discard.waitForExistence(timeout: 3) else { return }
        discard.tap()
        let sure = app.alerts.buttons["Discard flight"]
        if sure.waitForExistence(timeout: 5) { sure.tap() }
        XCTAssertTrue(discard.waitForNonExistence(timeout: 5))
    }

    // MARK: - 8. Stratux

    /// Needs the project's simulated Stratux on this Mac, whose loopback address the simulator shares:
    ///     PORT=9408 python3 stratux-pi/test/fake_stratux.py
    /// Set TEST_RUNNER_LIVE_STRATUX_PORT to use another port. A real receiver answers on port 80.
    ///
    /// Any stand-in will do if it answers both of these on that one port:
    ///   GET /getSituation, polled every 2 s: 200 with JSON holding at least
    ///       {"GPSLatitude": 42.36, "GPSLongitude": -71.01, "GPSFixQuality": 2, "GPSSatellites": 11,
    ///        "GPSAltitudeMSL": 2500.0, "GPSGroundSpeed": 120.0, "GPSTrueCourse": 270.0}
    ///       Fix quality must be above 0 and the position not 0,0, or the app treats it as no fix.
    ///   WebSocket /traffic: accept it and send one target per text message, for example
    ///       {"Icao_addr": 10485760, "Tail": "N1000", "Lat": 42.3, "Lng": -71.0, "Position_valid": true,
    ///        "Alt": 2000, "Speed": 150, "Speed_valid": true, "Track": 13, "Distance": 1852, "Age": 0.5}
    func testStratuxTrackTurnsTheArrow() throws {
        let port = ProcessInfo.processInfo.environment["LIVE_STRATUX_PORT"].flatMap { UInt16($0) } ?? 9408
        try XCTSkipUnless(Self.somethingListens(on: port),
                          "nothing on 127.0.0.1:\(port). Start it with: PORT=\(port) python3 stratux-pi/test/fake_stratux.py")
        let app = launch(["--open-settings", "--start-tab", "map", "-atc.stratuxHost", "127.0.0.1:\(port)"])
        // The switch is stored. Left on, every later launch would look for a receiver.
        addTeardownBlock {
            app.terminate(); app.launch()
            let link = self.stratuxSwitch(app)
            if (link.value as? String) == "1" { UITestToggle.flip(link) }
        }
        let link = stratuxSwitch(app)
        if (link.value as? String) == "0" { UITestToggle.flip(link) }
        shot("8-01-link-on")
        app.buttons["Done"].firstMatch.tap()

        XCTAssertTrue(app.staticTexts["STRATUX"].waitForExistence(timeout: 30), "the GPS bar is not using the Stratux")
        XCTAssertTrue(app.staticTexts["270°"].waitForExistence(timeout: 10), "the GPS bar does not show the Stratux track")
        centerMap(app)
        for _ in 0..<2 { app.buttons["map-zoom-in"].tap() }
        sleep(4)                                                   // the camera and the next position report
        XCTAssertTrue(app.staticTexts["STRATUX"].exists && app.staticTexts["270°"].exists, "the Stratux position did not last")
        shot("8-02-arrow-points-west")                             // the arrow itself has no label: look at this one
    }

    private func stratuxSwitch(_ app: XCUIApplication) -> XCUIElement {
        let page = el(app, "settings-cat-connections")
        XCTAssertTrue(page.waitForExistence(timeout: 60), "Settings did not open"); page.tap()
        let link = app.switches["stratux-enable"]
        XCTAssertTrue(link.waitForExistence(timeout: 10), "no Stratux switch")
        scroll(app, to: link)
        return link
    }

    /// A plain socket, because the runner's own rules on unencrypted web requests are not what is being tested.
    private static func somethingListens(on port: UInt16) -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { close(s) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
    }

    // MARK: - 9. What's new

    /// `--whats-new`, because a simulator build is number 1 and never shows the notes by itself.
    func testWhatsNewShows122() {
        let app = launch(["--whats-new"])
        let gotIt = app.buttons["whats-new-dismiss"]
        XCTAssertTrue(gotIt.waitForExistence(timeout: 30), "What's new did not open")
        for build in [122, 121, 120] { XCTAssertTrue(app.staticTexts["build \(build)"].exists, "no notes for build \(build)") }
        XCTAssertTrue(app.staticTexts["The map can turn again"].exists, "the build 122 notes are not these")
        XCTAssertLessThan(app.staticTexts["build 122"].frame.minY, app.staticTexts["build 121"].frame.minY, "newest first")
        shot("9-01-whats-new")
        app.swipeUp()
        shot("9-02-whats-new-more")
        gotIt.tap()
        XCTAssertTrue(gotIt.waitForNonExistence(timeout: 5), "Got it did not close the notes")
    }

    // MARK: - 10. Charts

    func testChartSwitching() throws {
        // No `--chart-layer`: it would override the saved chart on the relaunch.
        let app = launch(["--start-tab", "map", "--hold-ownship", "32.9", "-97.0", "3500", "270", "110"])
        try UITestLayout.requireRegularWidth(app, "The two-column layers panel")
        XCTAssertTrue(app.buttons["map-layers-menu"].waitForExistence(timeout: 30), "the map did not come up")
        pickChart("sectional", app)
        centerMap(app)
        let sectional = settledMap(app, "the sectional")
        shot("10-01-sectional")
        pickChart("ifrLow", app)
        let low = settledMap(app, "IFR low")
        shot("10-02-ifr-low")
        XCTAssertGreaterThan(low.difference(from: sectional), 0.25, "the sectional is still on screen under IFR low")
        pickChart("sectional", app)
        let back = settledMap(app, "the sectional again")
        shot("10-03-sectional-again")
        XCTAssertGreaterThan(back.difference(from: low), 0.25, "IFR low is still on screen under the sectional")

        app.terminate(); app.launch()
        centerMap(app)
        _ = settledMap(app, "the sectional after a relaunch")
        shot("10-04-relaunched")
    }

    private func pickChart(_ layer: String, _ app: XCUIApplication) {
        openLayers(app)
        let row = app.buttons["base-\(layer)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no \(layer) row"); row.tap()
        let outside = app.otherElements["PopoverDismissRegion"]
        XCTAssertTrue(outside.waitForExistence(timeout: 5)); outside.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "the layers panel did not close")
    }

    /// Waits for the download pill to stay away, then returns the map after checking that it is not blank.
    private func settledMap(_ app: XCUIApplication, _ what: String) -> MapLook {
        let busy = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Loading chart'")).firstMatch
        let zoomIn = app.staticTexts["Zoom in to load the chart here"]
        var quietSince = Date(), zooms = 0
        let settled = waitUntil(300) {
            if zoomIn.exists, zooms < 5 { app.buttons["map-zoom-in"].tap(); zooms += 1; quietSince = Date() }
            if busy.exists { quietSince = Date() }
            return Date().timeIntervalSince(quietSince) > 8
        }
        XCTAssertTrue(settled, "\(what) never finished loading")
        let wrong = app.staticTexts.matching(NSPredicate(
            format: "label BEGINSWITH 'Chart download failed' OR label BEGINSWITH 'Chart packs are switched off' OR label BEGINSWITH 'Pan and zoom in' OR label MATCHES 'No .* charts here' OR label BEGINSWITH 'Zoom in to load'")).firstMatch
        XCTAssertFalse(wrong.exists, "\(what) did not load")
        let look = MapLook(XCUIScreen.main.screenshot().image)
        XCTAssertFalse(look.isBlank, "\(what) is a blank map: \(look.summary)")
        return look
    }

    /// The middle of the map as a coarse grid of colors: enough to tell a chart from an empty map, and two charts apart.
    private struct MapLook {
        private static let side = 96
        private let cells: [UInt16]

        init(_ image: UIImage) {
            // Redrawn upright. Clear of the bars, the side buttons and the pills.
            let size = image.size, n = CGFloat(Self.side)
            let area = CGRect(x: size.width * 0.2, y: size.height * 0.35, width: size.width * 0.5, height: size.height * 0.35)
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let small = UIGraphicsImageRenderer(size: CGSize(width: n, height: n), format: format).image { ctx in
                ctx.cgContext.interpolationQuality = .none
                image.draw(in: CGRect(x: -area.minX * n / area.width, y: -area.minY * n / area.height,
                                      width: size.width * n / area.width, height: size.height * n / area.height))
            }
            var px = [UInt8](repeating: 0, count: Self.side * Self.side * 4)
            px.withUnsafeMutableBytes { buffer in
                let ctx = CGContext(data: buffer.baseAddress, width: Self.side, height: Self.side, bitsPerComponent: 8,
                                    bytesPerRow: Self.side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                ctx?.draw(small.cgImage!, in: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
            }
            cells = stride(from: 0, to: px.count, by: 4).map {
                UInt16(px[$0] >> 4) << 8 | UInt16(px[$0 + 1] >> 4) << 4 | UInt16(px[$0 + 2] >> 4)
            }
        }

        private var counts: [UInt16: Int] { Dictionary(cells.map { ($0, 1) }, uniquingKeysWith: +) }
        /// A chart has print all over it. An empty map is one or two flat colors with the aircraft on top.
        var isBlank: Bool { counts.count < 12 || Double(counts.values.max() ?? 0) > 0.97 * Double(cells.count) }
        var summary: String { "\(counts.count) colors, the most common on \(counts.values.max() ?? 0) of \(cells.count) points" }
        /// The share of points whose color changed.
        func difference(from other: MapLook) -> Double {
            Double(zip(cells, other.cells).filter { $0 != $1 }.count) / Double(cells.count)
        }
    }

    // MARK: - Getting around

    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-atc.onboardingDismissed", "YES", "--reset-widgets", "--reset-download-settings",
                                "--entitlement", "performance"] + arguments
        app.launch()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        return app
    }

    private func openLibrary(_ app: XCUIApplication) {
        let open = app.buttons["faraim"]
        XCTAssertTrue(open.waitForExistence(timeout: 60), "no FAR/AIM button on the Plates tab"); open.tap()
        XCTAssertTrue(searchField(app, "91.155, “fuel”, “squawk 7600”").waitForExistence(timeout: 15), "the library did not open")
    }

    private func downloadPart(_ part: String, _ app: XCUIApplication) {
        let row = el(app, "faraim-part-\(part)")
        let get = app.buttons["Download Part \(part)"]
        for _ in 0..<15 where !row.exists && !get.exists { app.swipeUp(velocity: .slow) }
        if !row.exists {
            scroll(app, to: get); get.tap()
            XCTAssertTrue(row.waitForExistence(timeout: 120), "Part \(part) did not download: \(message(app))")
        }
        for _ in 0..<15 where !app.staticTexts["Aeronautical Information Manual"].exists && !el(app, "faraim-open-aim").exists {
            app.swipeDown(velocity: .slow)                         // back to the top for whatever is next
        }
    }

    /// The PDF, then the text edition with its figures. Up to six minutes in all.
    private func downloadAIM(_ app: XCUIApplication) {
        let deadline = Date().addingTimeInterval(360)
        let ready = labelled(app, "faraim-open-aim", contains: "Text edition")
        if ready.waitForExistence(timeout: 3) { return }
        let get = app.buttons["faraim-download-aim"], getText = app.buttons["faraim-download-aim-text"]
        if get.exists { get.tap() } else if getText.exists { getText.tap() }
        XCTAssertTrue(ready.waitForExistence(timeout: deadline.timeIntervalSinceNow), "the AIM did not download: \(message(app))")
    }

    /// The library's own words when a download stops.
    private func message(_ app: XCUIApplication) -> String {
        let m = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS 'did not' OR label CONTAINS 'Could not' OR label CONTAINS 'stopped' OR label CONTAINS 'incomplete' OR label CONTAINS 'No network' OR label CONTAINS 'Wi-Fi only'")).firstMatch
        return m.exists ? m.label : "no message shown"
    }

    private func ask(_ question: String, _ app: XCUIApplication) {
        let open = app.buttons["ask"]
        XCTAssertTrue(open.waitForExistence(timeout: 60), "no Ask button on the Plates tab"); open.tap()
        type(question, into: el(app, "assistant-question"))
        let go = app.buttons["Ask"].firstMatch
        XCTAssertTrue(go.waitForExistence(timeout: 10), "nothing to send the question with"); go.tap()
    }

    /// An airport's card on its Weather tab.
    private func openWeather(_ airport: String) -> XCUIApplication {
        let app = launch(["--preview-airport", airport])
        let weather = app.buttons["Weather"].firstMatch
        XCTAssertTrue(weather.waitForExistence(timeout: 40), "\(airport): no Weather tab on the airport card"); weather.tap()
        XCTAssertTrue(el(app, "weather-subtabs").waitForExistence(timeout: 10), "\(airport): the Weather tab is empty")
        return app
    }

    private func openAircraftSettings(_ app: XCUIApplication) {
        let page = el(app, "settings-cat-aircraft")
        XCTAssertTrue(page.waitForExistence(timeout: 60), "Settings did not open"); page.tap()
        XCTAssertTrue(el(app, "aircraft-hangar-add").waitForExistence(timeout: 15), "the aircraft page did not open")
    }

    private func openLayers(_ app: XCUIApplication) {
        let menu = app.buttons["map-layers-menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 30), "no layers button"); menu.tap()
    }

    private func centerMap(_ app: XCUIApplication) {
        let center = app.buttons["map-center-ownship"]
        XCTAssertTrue(center.waitForExistence(timeout: 30), "the map did not come up"); center.tap()
        sleep(3)
    }

    // MARK: - Finding things

    private func el(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// By id and words together: SwiftUI can put one id on a row and on the texts inside it.
    private func labelled(_ app: XCUIApplication, _ id: String, contains text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", id, text)).firstMatch
    }

    /// By its prompt: the Plates tab has a search field of its own behind the sheet.
    private func searchField(_ app: XCUIApplication, _ prompt: String) -> XCUIElement {
        app.searchFields.matching(NSPredicate(format: "placeholderValue == %@ OR label == %@", prompt, prompt)).firstMatch
    }

    private func type(_ text: String, into field: XCUIElement) {
        XCTAssertTrue(field.waitForExistence(timeout: 20), "nowhere to type \(text)")
        field.tap()
        field.typeText(text)
    }

    private func assertTitle(_ app: XCUIApplication, begins text: String, timeout: TimeInterval = 30, _ why: String) {
        let bar = app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH %@", text)).firstMatch
        let title = app.navigationBars.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
        XCTAssertTrue(waitUntil(timeout) { bar.exists || title.exists }, why)
    }

    private func waitUntil(_ timeout: TimeInterval, _ done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() {
            guard Date() < deadline else { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return true
    }

    /// By position, not `isHittable`, as in `FAAChartFallbackUITests`. Goes back up for a row that is above.
    private func scroll(_ app: XCUIApplication, to e: XCUIElement) {
        let window = app.windows.firstMatch.frame
        let visible = window.insetBy(dx: 0, dy: window.height * 0.27)
        var last: CGRect?
        for _ in 0..<25 {
            let frame = e.exists ? e.frame : nil
            if let frame {
                if visible.contains(CGPoint(x: frame.midX, y: frame.midY)) || frame == last { return }     // there, or the end
            }
            last = frame
            if let frame, frame.midY < visible.minY { app.swipeDown(velocity: .slow) } else { app.swipeUp(velocity: .slow) }
        }
    }

    /// The same inside the layers popover, dragging over the row's own column so the swipe stays in the panel.
    private func reveal(_ e: XCUIElement, _ app: XCUIApplication) {
        let window = app.windows.firstMatch.frame
        for _ in 0..<8 where e.frame.midY > window.height * 0.75 {
            drag(app, x: (e.frame.midX - window.minX) / window.width, from: 0.6, to: 0.35)
        }
    }

    /// Waits `first` seconds, then looks down the airport card and back up. Swiping the whole app would pan the map
    /// behind the card and close it.
    private func dragUntil(_ app: XCUIApplication, _ e: XCUIElement, first: TimeInterval) -> Bool {
        if e.waitForExistence(timeout: first) { return true }
        let list = app.collectionViews.firstMatch
        guard list.exists else { return false }
        for (from, to) in [(0.75, 0.45), (0.45, 0.75)] {
            for _ in 0..<8 {
                drag(list, x: 0.5, from: from, to: to)
                if e.waitForExistence(timeout: 1) { return true }
            }
        }
        return false
    }

    private func drag(_ e: XCUIElement, x: CGFloat, from: CGFloat, to: CGFloat) {
        e.coordinate(withNormalizedOffset: CGVector(dx: x, dy: from))
            .press(forDuration: 0.05, thenDragTo: e.coordinate(withNormalizedOffset: CGVector(dx: x, dy: to)),
                   withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }
}
