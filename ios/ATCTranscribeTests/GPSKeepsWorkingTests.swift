import XCTest
import CoreLocation
@testable import ATCTranscribe

/// No GPS state may switch a feature off. One test per tool, and each asks it the same question under a coarse,
/// a poor, a doubtful and a lost position: do you still answer?
///
/// The old rule was the opposite. One odd pair of readings took the present position away from every tool for a
/// minute, in flight, and the pilot who reported it said the app had stopped using GPS.
@MainActor
final class GPSKeepsWorkingTests: XCTestCase {

    enum Signal: CaseIterable { case degraded, unreliable, suspect, lost }

    private let start = Coord(lat: 42.40, lon: -71.29)
    private var saved: [String: Any?] = [:]
    private static let touched = ["atc.autoPackBag", "atc.map.hazards", "atc.map.tfrs", "atc.alert.convective",
                                  "atc.alert.radarcells"]

    override func setUp() {
        super.setUp()
        FlightPlan.clear()
        AppModel.hazardCacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gps-works-\(UUID().uuidString)")
        for k in Self.touched { saved[k] = UserDefaults.standard.object(forKey: k) }
        for k in Self.touched { UserDefaults.standard.set(false, forKey: k) }        // keep off the network
    }

    override func tearDown() {
        AppModel.hazardCacheDirectory = nil
        for (k, v) in saved { UserDefaults.standard.set(v, forKey: k) }
        FlightPlan.clear()
        super.tearDown()
    }

    /// A minute and a quarter north at 116 kt, then the bad signal. The clock is left where the trace ended.
    private func model(_ signal: Signal, altitude: Double = 1500, before: (AppModel) -> Void = { _ in }) -> AppModel {
        let m = AppModel()
        m.thermalSerious = true                          // the live feeds stay paused
        before(m)
        let t0 = Date()
        for s in 0...195 {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            var r = GPSAlertTraceTests.Reading(north: Double(s) * 60, altitude: altitude)
            if s > 75 {
                switch signal {
                case .degraded:   r.accuracy = 60
                case .unreliable: r.accuracy = 250
                case .suspect:    r.east = 3_700
                case .lost:       break
                }
            }
            if s <= 75 || signal != .lost { GPSAlertTraceTests.deliver(r, at: now, to: m, from: start) }
            if signal != .lost, s == 125 { return m }
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
        }
        return m
    }

    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<150 {
            if done() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return done()
    }

    func testTheTracesReachTheStatesTheyAreNamedFor() {
        XCTAssertEqual(model(.degraded).gpsIntegrity.state, .degraded)
        XCTAssertEqual(model(.unreliable).gpsIntegrity.state, .unreliable)
        XCTAssertEqual(model(.suspect).gpsIntegrity.state, .suspect)
        XCTAssertTrue(model(.lost).gpsIntegrity.isFixStale)
    }

    // The map, the plate, follow, the route view and the object cards all draw from this one point.
    func testThePresentPositionStays() {
        for signal in Signal.allCases {
            let m = model(signal)
            XCTAssertNotNil(m.presentPosition, "\(signal)")
            XCTAssertEqual(m.presentPositionIsOld, signal == .lost, "\(signal)")
        }
    }

    func testDirectToStartsAtTheAirplane() throws {
        for signal in Signal.allCases {
            let m = model(signal)
            m.directTo("KBOS")
            let here = try XCTUnwrap(m.presentPosition)
            XCTAssertEqual(m.flightPlan?.departure, UserPoint.token(here), "\(signal)")
        }
    }

    func testEngagingANearestAirportIsAccepted() {
        let field = AirportData.Airport(ident: "KBOS", icao: "KBOS", name: "BOSTON", coord: Coord(lat: 42.36, lon: -71.0),
                                        elevationFt: 19, ownership: "PU", use: "PU", status: "O", tower: "ATCT",
                                        fuel: "100LL", siteType: "A", far139: "")
        let c = NRSTCandidate(airport: field, distanceNm: 12, bearingTrueDeg: 120, reachability: .clear,
                              arrivalMarginFt: 2000, category: .vfr, wxAgeMinutes: 5, longestRunwayFt: 9000,
                              longestRunwayPaved: true, longestRunwayLit: true, terrainRiseFt: 0, score: 0.7)
        for signal in Signal.allCases {
            XCTAssertEqual(model(signal).engageNRST(c), .engaged, "\(signal)")
        }
    }

    func testTheNearestListStillHasAirports() async throws {
        for signal in Signal.allCases {
            let m = model(signal)
            await m.refreshNRST(weather: [:])
            let found = try XCTUnwrap(m.nrstAssessment, "\(signal)")
            XCTAssertFalse(found.candidates.isEmpty, "\(signal)")
        }
    }

    func testHeightAboveGroundStays() throws {
        try XCTSkipUnless(TerrainElevation.shared.status == .ready, "no bundled grid")
        for signal in Signal.allCases {
            XCTAssertNotNil(model(signal).aglResult.reading, "\(signal)")
        }
    }

    func testTheRouteTimesStay() async {
        for signal in Signal.allCases {
            let m = model(signal)
            m.directTo("KBOS")
            let answered = await eventually { m.liveETAs != nil }
            XCTAssertTrue(answered, "\(signal)")
        }
    }

    // MARK: warnings

    private func storm() -> ConvectiveCell {
        let c = Coord(lat: 42.49, lon: -71.27)
        let now = Date()
        return ConvectiveCell(id: "gps-storm", label: "Convective SIGMET 1C",
                              polygon: [Coord(lat: c.lat - 0.2, lon: c.lon - 0.2), Coord(lat: c.lat - 0.2, lon: c.lon + 0.2),
                                        Coord(lat: c.lat + 0.2, lon: c.lon + 0.2), Coord(lat: c.lat + 0.2, lon: c.lon - 0.2)],
                              topsFtMSL: 45_000, baseFtMSL: nil, observedAt: now, validUntil: now.addingTimeInterval(3600),
                              severity: nil, movingFromDeg: nil, motionKt: nil)
    }

    func testTheStormWarningGoesOn() async {
        for signal in Signal.allCases {
            let m = model(signal) { $0.convectiveAlertsEnabled = true }
            m.applyConvective([storm()], snapshotAt: Date())
            let warned = await eventually { !m.convectiveThreats.isEmpty }
            XCTAssertTrue(warned, "\(signal)")
        }
    }

    func testTheHazardWarningGoesOn() async {
        for signal in Signal.allCases {
            let m = model(signal) { $0.showHazards = true }
            m.applyHazards([EONETEvent(id: "gps-fire", title: "Fire", category: .wildfires, updatedAt: Date(),
                                       point: Coord(lat: 42.47, lon: -71.29), polygon: [], track: [])], snapshotAt: Date())
            let warned = await eventually { m.hazardAlert?.vicinityHits.isEmpty == false }
            XCTAssertTrue(warned, "\(signal)")
        }
    }

    /// Low by more than a thousand feet, a mile short of a fix with a published altitude.
    func testTheAltitudeWarningGoesOn() async throws {
        let m0 = AppModel()
        m0.thermalSerious = true
        var short: Coord?
        var approach: CIFPProcedure?
        for a in CIFP.approaches(airport: "KBED").prefix(12) where short == nil {
            m0.activateApproach(a, entry: .vectors)
            _ = await eventually { m0.constraintRoute.count >= 2 && m0.constraintRoute.contains { $0.constraint?.altText != nil } }
            let route = m0.constraintRoute
            for i in 1..<max(route.count, 2) where i < route.count && short == nil {
                guard let off = route[i].constraint?.altitudeDeviation(300), off < -1000 else { continue }
                let back = Geo.bearing(route[i].coord, route[i - 1].coord)
                let p = Geo.point(from: route[i].coord, bearingDeg: back, distanceNm: 1)
                guard RouteETAs.activeLeg(route.map(\.coord), present: p).index == i else { continue }
                short = p
                approach = a
            }
        }
        let here = try XCTUnwrap(short), flown = try XCTUnwrap(approach)
        for signal in Signal.allCases {
            let m = AppModel()
            m.thermalSerious = true
            m.activateApproach(flown, entry: .vectors)
            let ready = await eventually { m.constraintRoute.count >= 2 }
            XCTAssertTrue(ready)
            hold(m, at: here, signal)
            XCTAssertNotNil(m.constraintWarning, "\(signal)")
        }
    }

    /// Crawl near one place, low, and spoil the signal there. The altitude stays well known.
    private func hold(_ m: AppModel, at place: Coord, _ signal: Signal) {
        let t0 = Date()
        for s in 0...150 {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            var r = GPSAlertTraceTests.Reading(speed: 3, altitude: 91, verticalAccuracy: 6)
            if s > 75 {
                switch signal {
                case .degraded:   r.accuracy = 60
                case .unreliable: r.accuracy = 250
                case .suspect:    r.east = 700
                case .lost:       break
                }
            }
            if signal != .lost || s <= 75 { GPSAlertTraceTests.deliver(r, at: now, to: m, from: place) }
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
        }
    }

    // MARK: the recorder

    /// The one tool that must stop: a point that no longer moves is not a flight.
    func testTheRecorderKeepsRecordingButNotAFrozenPoint() {
        for signal in Signal.allCases {
            XCTAssertEqual(model(signal).currentBreadcrumbFix() == nil, signal == .lost, "\(signal)")
        }
    }

    // MARK: coming back

    func testThePositionIsLiveAgainWithTheFirstFix() {
        let m = model(.lost)
        let now = m.gpsClock().addingTimeInterval(1)
        m.gpsClock = { now }
        GPSAlertTraceTests.deliver(.init(north: 12_000), at: now, to: m, from: start)
        XCTAssertFalse(m.presentPositionIsOld)
        XCTAssertNotNil(m.currentBreadcrumbFix())
    }
}
