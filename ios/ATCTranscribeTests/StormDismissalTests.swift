import XCTest
import CoreLocation
@testable import ATCTranscribe

/// Closing a storm warning silences that warning and nothing else, and a new one is signalled once.
final class StormDismissalTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_793_753_700)

    /// A still storm, a 12 NM box about (lat, lon).
    private func storm(_ id: String, lat: Double = 40, lon: Double = -90, radar: Bool = false) -> ConvectiveCell {
        var c = ConvectiveCell(id: id, label: id,
                               polygon: [Coord(lat: lat - 0.1, lon: lon - 0.13), Coord(lat: lat - 0.1, lon: lon + 0.13),
                                         Coord(lat: lat + 0.1, lon: lon + 0.13), Coord(lat: lat + 0.1, lon: lon - 0.13)],
                               topsFtMSL: nil, baseFtMSL: nil, observedAt: now, validUntil: now.addingTimeInterval(7_200),
                               severity: nil, movingFromDeg: nil, motionKt: nil)
        if radar { c.source = .radar; c.dismissOverride = id }
        return c
    }

    /// South of the storm at (40, -90) and close: east passes it, north flies into it.
    private func ownship(_ track: Double) -> ConvectiveOwnship {
        ConvectiveOwnship(position: Coord(lat: 39.7, lon: -90), altitudeFtMSL: 8_000, trackDeg: track, groundSpeedKt: 120)
    }

    private func threat(_ cell: ConvectiveCell, _ kind: ConvectiveThreat.Kind) -> ConvectiveThreat {
        ConvectiveThreat(cell: cell, minutesToBreach: 0, minutesToPenetration: kind == .penetration ? 5 : nil,
                         closestApproachNm: kind == .penetration ? 0 : 12, dataAgeMin: 1, driftUncertaintyNm: 0,
                         vertical: .topsUnknown, isExpired: false)
    }

    // MARK: closing a warning

    func testClosingAmberDoesNotHideRed() {
        let c = storm("WST-7C")
        let closed: [String: ConvectiveThreat.Kind] = [c.dismissKey: .proximity]
        XCTAssertEqual(ConvectiveAlert.threats(cells: [c], ownship: ownship(90), now: now).first?.kind, .proximity)
        XCTAssertTrue(ConvectiveAlert.threats(cells: [c], ownship: ownship(90), now: now, dismissed: closed).isEmpty)
        XCTAssertEqual(ConvectiveAlert.threats(cells: [c], ownship: ownship(0), now: now, dismissed: closed).first?.kind,
                       .penetration)
    }

    func testClosingRedCoversAmberToo() {
        let c = storm("WST-7C")
        for track in [0.0, 90] {
            XCTAssertTrue(ConvectiveAlert.threats(cells: [c], ownship: ownship(track), now: now,
                                                  dismissed: [c.dismissKey: .penetration]).isEmpty)
        }
    }

    func testClosedWarningsDoNotUseUpTheBanner() {
        let old = (0..<4).map { storm("OLD-\($0)") }, new = storm("NEW", lat: 40.02)
        let closed = Dictionary(uniqueKeysWithValues: old.map { ($0.dismissKey, ConvectiveThreat.Kind.proximity) })
        XCTAssertEqual(ConvectiveAlert.threats(cells: old + [new], ownship: ownship(90), now: now,
                                               dismissed: closed).map(\.cell.id), ["NEW"])
    }

    // MARK: when to signal

    func testANewWarningIsSignalledOnce() {
        var a = StormAnnouncer()
        let c = storm("WST-7C")
        XCTAssertEqual(a.newWarning(in: [threat(c, .proximity)], live: [c], now: now)?.kind, .proximity)
        XCTAssertNil(a.newWarning(in: [threat(c, .proximity)], live: [c], now: now.addingTimeInterval(30)))
        XCTAssertEqual(a.newWarning(in: [threat(c, .penetration)], live: [c], now: now.addingTimeInterval(60))?.kind,
                       .penetration, "amber to red is worse news")
        XCTAssertNil(a.newWarning(in: [threat(c, .proximity)], live: [c], now: now.addingTimeInterval(90)))
        XCTAssertNil(a.newWarning(in: [threat(c, .penetration)], live: [c], now: now.addingTimeInterval(120)),
                     "a wavering track was heard the first time")
    }

    func testCrossingTheRangeLineDoesNotRepeatTheSignal() {
        var a = StormAnnouncer()
        let c = storm("WST-7C")
        XCTAssertNotNil(a.newWarning(in: [threat(c, .proximity)], live: [c], now: now))
        for k in 1...60 {
            let t = now.addingTimeInterval(Double(k) * 60)
            XCTAssertNil(a.newWarning(in: k % 2 == 0 ? [threat(c, .proximity)] : [], live: [c], now: t))
        }
    }

    func testSeveralNewWarningsAreOneSignalForTheWorst() {
        var a = StormAnnouncer()
        let one = storm("ONE"), two = storm("TWO")
        let all = [threat(two, .penetration), threat(one, .proximity)]
        XCTAssertEqual(a.newWarning(in: all, live: [one, two], now: now)?.cell.id, "TWO")
        XCTAssertNil(a.newWarning(in: [threat(one, .proximity)], live: [one, two], now: now))
    }

    func testARadarStormThatDriftsIntoANewNameIsNotNew() {
        var a = StormAnnouncer()
        var t = now
        for k in 0..<20 {                                   // 5 NM north every five minutes
            let c = storm("RDR-\(k)", lat: 40 + Double(k) * 0.083, radar: true)
            let signal = a.newWarning(in: [threat(c, .proximity)], live: [c], now: t)
            XCTAssertEqual(signal != nil, k == 0, "frame \(k)")
            t += 300
        }
        let far = storm("RDR-far", lat: 44, radar: true)
        XCTAssertNotNil(a.newWarning(in: [threat(far, .proximity)], live: [far], now: t), "another storm is")
    }

    func testAFeedGapIsForgivenAndAReissueIsNew() {
        var a = StormAnnouncer()
        let c = storm("WST-7C")
        XCTAssertNotNil(a.newWarning(in: [threat(c, .penetration)], live: [c], now: now))
        XCTAssertNil(a.newWarning(in: [], live: [], now: now.addingTimeInterval(300)))
        XCTAssertNil(a.newWarning(in: [threat(c, .penetration)], live: [c], now: now.addingTimeInterval(600)))
        let again = ConvectiveCell(id: "WST-7C", label: "7C", polygon: c.polygon, topsFtMSL: nil, baseFtMSL: nil,
                                   observedAt: now.addingTimeInterval(3_600), validUntil: now.addingTimeInterval(9_000),
                                   severity: nil, movingFromDeg: nil, motionKt: nil)
        XCTAssertNotNil(a.newWarning(in: [threat(again, .penetration)], live: [again], now: now.addingTimeInterval(3_600)))
    }

    @MainActor func testTheSoundIsInTheApp() { XCTAssertTrue(StormSignal.hasSound) }
}

/// The same through `AppModel`: a report arrives, the pilot closes the banner, the track changes.
@MainActor
final class StormWarningModelTests: XCTestCase {

    private var lat = 39.7
    private var fixAt = Date()
    private var saved: [String: Any?] = [:]
    private static let keys = ["atc.autoPackBag", "atc.map.tfrs", "atc.alert.convective", "atc.alert.radarcells"]

    override func setUp() {
        super.setUp()
        QuietQueue.begin()
        FlightPlan.clear()
        fixAt = Date().addingTimeInterval(-10)               // here: every test case is made before the first one runs
        AppModel.hazardCacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for k in Self.keys { saved[k] = UserDefaults.standard.object(forKey: k); UserDefaults.standard.set(false, forKey: k) }
    }

    override func tearDown() {
        QuietQueue.end()
        AppModel.hazardCacheDirectory = nil
        for (k, v) in saved {
            if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
        }
        super.tearDown()
    }

    /// Each call is two seconds and 0.001° further on: a new track from the very same spot is not
    /// published, and a move faster than the airplane reads as a GPS jump.
    private func fly(_ m: AppModel, track: Double) {
        lat += 0.001
        fixAt += 2
        m.deviceLocation.locationManager(CLLocationManager(), didUpdateLocations: [
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: -90), altitude: 2_400,
                       horizontalAccuracy: 8, verticalAccuracy: 8, course: track, speed: 55, timestamp: fixAt)])
        m.refreshConvectiveAlert()
    }

    private func storm(_ id: String, lat: Double) -> ConvectiveCell {
        ConvectiveCell(id: id, label: id,
                       polygon: [Coord(lat: lat - 0.1, lon: -90.13), Coord(lat: lat - 0.1, lon: -89.87),
                                 Coord(lat: lat + 0.1, lon: -89.87), Coord(lat: lat + 0.1, lon: -90.13)],
                       topsFtMSL: nil, baseFtMSL: nil, observedAt: Date(), validUntil: Date().addingTimeInterval(3_600),
                       severity: nil, movingFromDeg: nil, motionKt: nil)
    }

    private func pausedModel(_ heard: @escaping (String) -> Void) -> AppModel {
        let m = AppModel()
        m.thermalSerious = true                                  // no live feed over what the test hands in
        m.stormSignal = heard
        m.convectiveAlertsEnabled = true
        return m
    }

    /// iOS plays no sound while the engine listener has the microphone. Such a storm must not count as announced.
    func testAStormWaitsForTheMicrophoneToClose() async throws {
        var heard: [String] = [], isOpen = true, asked = 0
        let m = pausedModel { heard.append($0) }
        m.makeRoomForSignal = { asked += 1; return !isOpen }
        fly(m, track: 0)
        m.applyConvective([storm("7C", lat: 40)], snapshotAt: Date())
        await waitUntil("the banner") { !m.convectiveThreats.isEmpty }
        XCTAssertEqual(heard.count, 0)
        isOpen = false
        m.refreshConvectiveAlert()
        await waitUntil("the signal") { !heard.isEmpty }
        m.refreshConvectiveAlert()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(heard.count, 1)
        XCTAssertEqual(asked, 2, "listening in flight is interrupted only for a storm that nobody was told about")
    }

    func testAmberClosedThenTurningInShowsRedAndSignalsOnceEach() async throws {
        var heard: [String] = []
        let m = pausedModel { heard.append($0) }
        fly(m, track: 90)
        let cell = storm("7C", lat: 40)
        m.applyConvective([cell], snapshotAt: Date())
        await waitUntil("the amber warning") { m.convectiveThreats.first?.kind == .proximity }
        XCTAssertEqual(heard.count, 1)
        m.dismissConvectiveAlert()
        XCTAssertTrue(m.convectiveThreats.isEmpty)
        XCTAssertEqual(m.convectiveDismissal(of: cell, threat: m.convectiveThreat(for: cell)), .proximity)

        fly(m, track: 0)
        await waitUntil("the red warning") { m.convectiveThreats.first?.kind == .penetration }
        XCTAssertEqual(heard.count, 2)
        XCTAssertTrue(try XCTUnwrap(heard.last).hasPrefix("Storm warning. Entering 7C"), heard.last ?? "")
        XCTAssertNil(m.convectiveDismissal(of: cell, threat: m.convectiveThreat(for: cell)),
                     "the card must not say closed while the red banner is up")

        m.dismissConvectiveAlert()
        fly(m, track: 90)
        try await Task.sleep(nanoseconds: 300_000_000)           // an absence: nothing to wait for
        XCTAssertTrue(m.convectiveThreats.isEmpty, "closing red covers amber")
        XCTAssertEqual(heard.count, 2)
    }

    func testTheXClosesOnlyTheStormItNamed() async throws {
        var heard: [String] = []
        let m = pausedModel { heard.append($0) }
        fly(m, track: 90)
        m.applyConvective([storm("NEAR", lat: 40), storm("FAR", lat: 40.02)], snapshotAt: Date())
        await waitUntil("both warnings") { m.convectiveThreats.count == 2 }
        let named = try XCTUnwrap(m.convectiveThreats.first?.cell.id)
        m.dismissConvectiveAlert()
        try await Task.sleep(nanoseconds: 300_000_000)           // let the recompute land
        XCTAssertEqual(m.convectiveThreats.count, 1)
        XCTAssertNotEqual(m.convectiveThreats.first?.cell.id, named)
        XCTAssertEqual(heard.count, 1, "the second storm was part of the first signal")
    }
}
