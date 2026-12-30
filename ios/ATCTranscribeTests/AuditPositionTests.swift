import XCTest
import CoreLocation
@testable import ATCTranscribe

/// Audit 2026-12: an old position, an old storm or a feed that failed must never look current.
/// Fixes arrive through CoreLocation's own delegate method and ticks take an injected clock.
@MainActor
final class AuditPositionTests: XCTestCase {

    private let bostonLat = 42.47, bostonLon = -71.29
    private var savedDefaults: [String: Any?] = [:]
    private static let touchedKeys = ["atc.autoPackBag", "atc.map.hazards", "atc.map.tfrs",
                                      "atc.alert.convective", "atc.alert.radarcells"]

    override func setUp() {
        super.setUp()
        FlightPlan.clear()
        for k in Self.touchedKeys { savedDefaults[k] = UserDefaults.standard.object(forKey: k) }
        for k in Self.touchedKeys { UserDefaults.standard.set(false, forKey: k) }    // keep off the network
    }

    override func tearDown() {
        for (k, v) in savedDefaults {
            if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
        }
        FlightPlan.clear()
        super.tearDown()
    }

    private func location(lat: Double = 42.47, lon: Double = -71.29, speed: Double = 60,
                          at: Date = Date()) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                   altitude: 1500, horizontalAccuracy: 8, verticalAccuracy: 8,
                   course: 90, speed: speed, timestamp: at)
    }

    private func deliver(_ l: CLLocation, to d: DeviceLocation) {
        d.locationManager(CLLocationManager(), didUpdateLocations: [l])
    }

    /// Wait for main-actor hops and detached work, up to two seconds.
    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if done() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return done()
    }

    // MARK: state-1, hazards-06, math-6 — back from the background

    func testStoppingForgetsThePosition() {
        let d = DeviceLocation()
        deliver(location(), to: d)
        XCTAssertNotNil(d.coord)
        d.stop()
        XCTAssertNil(d.coord, "nothing would ever call this point stale again")
        XCTAssertNil(d.fix)
        XCTAssertNil(d.lastFix)
        XCTAssertNil(d.trustedCoord)
    }

    func testALocationCachedFromBeforeIsNotAPosition() {
        let d = DeviceLocation()
        deliver(location(at: Date().addingTimeInterval(-600)), to: d)
        XCTAssertNil(d.coord, "CoreLocation hands back an old location first; it is not where we are")
        deliver(location(), to: d)
        XCTAssertNotNil(d.coord)
    }

    // MARK: hazards-10 — permission refused, then restored

    func testAGrantAfterARefusalStartsGPS() {
        let d = DeviceLocation()
        d.start()
        deliver(location(), to: d)
        d.authorizationChanged(to: .denied)
        XCTAssertFalse(d.isRunning)
        XCTAssertNil(d.coord, "a withdrawn permission leaves nothing to age the old point")
        d.authorizationChanged(to: .authorizedWhenInUse)
        XCTAssertTrue(d.isRunning)
        d.stop()
        d.authorizationChanged(to: .authorizedWhenInUse)
        XCTAssertFalse(d.isRunning, "stopped on purpose stays stopped")
    }

    // MARK: math-3, math-7, plate ownship — fixes that stop

    func testNumbersStopWhenMovingFixesStop() {
        let d = DeviceLocation()
        deliver(location(), to: d)
        d.checkStaleness(now: Date().addingTimeInterval(12))
        XCTAssertNotNil(d.coord, "the map keeps drawing the airplane, marked")
        XCTAssertNil(d.trustedCoord, "a plate must not")
        XCTAssertFalse(d.integrity.isTrustedForGuidance)
        let r = GPSReadout.merge(stratux: nil, device: d.fix)
        XCTAssertEqual(r.source, .none)
        XCTAssertNil(r.altitudeFtMSL)
        XCTAssertEqual(GPSBottomBar.signalWord(r.fixQuality), "No signal")
        XCTAssertNotNil(d.lastFix)
    }

    func testAParkedAircraftIsNeverStale() {
        let d = DeviceLocation()
        deliver(location(speed: 0), to: d)
        d.checkStaleness(now: Date().addingTimeInterval(3600))
        XCTAssertNotNil(d.fix)
        XCTAssertNotNil(d.trustedCoord, "an hour on the ramp is not a lost signal")
    }

    /// Braking to a stop moves less than 15 m, so the last fix published must not keep the taxi speed.
    func testBrakingToAStopIsNotALostSignal() {
        let d = DeviceLocation()
        let now = Date()
        deliver(location(speed: 6, at: now.addingTimeInterval(-2)), to: d)
        deliver(location(lat: bostonLat + 0.00005, speed: 0, at: now), to: d)
        XCTAssertEqual(d.fix?.groundSpeedMps, 0)
        d.checkStaleness(now: now.addingTimeInterval(120))
        XCTAssertFalse(d.integrity.isFixStale)
        XCTAssertNotNil(d.fix)
    }

    func testAParkedReceiverDoesNotRepublishEverySecond() {
        var a = DeviceFix(coord: Coord(lat: 42, lon: -71), altitudeMSLm: 50, groundSpeedMps: 0.1,
                          courseDeg: nil, horizontalAccuracyM: 5)
        var b = a
        b.coord = Coord(lat: 42.00002, lon: -71)
        XCTAssertFalse(DeviceLocation.isWorthPublishing(b, after: a))
        b.coord = Coord(lat: 42.001, lon: -71)
        XCTAssertTrue(DeviceLocation.isWorthPublishing(b, after: a))
        a.altitudeMSLm = nil
        XCTAssertTrue(DeviceLocation.isWorthPublishing(b, after: a))
        XCTAssertTrue(DeviceLocation.isWorthPublishing(b, after: nil))
    }

    func testTheModelStopsReportingAndRecordingAStaleFix() {
        let m = AppModel()
        deliver(location(), to: m.deviceLocation)
        XCTAssertNotNil(m.currentBreadcrumbFix())
        m.deviceLocation.checkStaleness(now: Date().addingTimeInterval(12))
        XCTAssertTrue(m.gpsIntegrity.isFixStale)
        XCTAssertNil(m.aglResult.reading)
        XCTAssertNil(m.currentBreadcrumbFix(), "a gap, not an aircraft standing still")
        XCTAssertNotNil(m.gpsFix, "the predicted sky still needs a place to predict for")
    }

    func testNRSTUsesTheReceiversLastAltitudeWithItsOwnTime() throws {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        var fix = DeviceFix(coord: Coord(lat: 42, lon: -71), altitudeMSLm: 1000, groundSpeedMps: 60,
                            courseDeg: 90, horizontalAccuracyM: 5)
        fix.timestamp = t
        let a = try XCTUnwrap(AppModel.newerAltitude(nil, fix))
        XCTAssertEqual(a.at, t)
        XCTAssertEqual(a.ftMSL, 3280.8, accuracy: 0.1)
        let newer = AppModel.newerAltitude((ftMSL: 5000, at: t.addingTimeInterval(5)), fix)
        XCTAssertEqual(newer?.ftMSL, 5000)
        fix.altitudeMSLm = nil
        XCTAssertNil(AppModel.newerAltitude(nil, fix))
    }

    // MARK: math-2 — Stratux

    func testALostStratuxLinkWithdrawsItsFix() {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertFalse(StratuxService.gpsIsLost(lastAnswer: t, now: t.addingTimeInterval(2)))
        XCTAssertTrue(StratuxService.gpsIsLost(lastAnswer: t, now: t.addingTimeInterval(5)))
        XCTAssertFalse(StratuxService.gpsIsLost(lastAnswer: nil, now: t))
        XCTAssertEqual(AppModel.stratuxOwnshipMaxAge, StratuxService.gpsMaxAge, "one limit")
    }

    // MARK: state-5 — dismissed for this leg

    func testADismissedAltitudeWarningRearmsOncePastTheFix() {
        let route = [("AAA", Coord(lat: 42, lon: -72)), ("BBB", Coord(lat: 42, lon: -71.5)),
                     ("CCC", Coord(lat: 42, lon: -71))].map { (ident: $0.0, coord: $0.1) }
        func passed(_ lon: Double) -> Bool {
            AppModel.constraintLegPassed(dismissed: "BBB", route: route, here: Coord(lat: 42, lon: lon))
        }
        XCTAssertFalse(passed(-71.7), "still on the leg")
        XCTAssertFalse(passed(-71.495), "at the turn, where the active leg flickers")
        XCTAssertTrue(passed(-71.4))
    }

    // MARK: state-6 — packing the flight bag

    func testARouteIsPackedOnlyWhenEveryPlateArrived() {
        XCTAssertTrue(AppModel.routeIsSettled(done: 40, total: 40, failed: 0))
        XCTAssertTrue(AppModel.routeIsSettled(done: 0, total: 0, failed: 0), "all on disk already")
        XCTAssertFalse(AppModel.routeIsSettled(done: 40, total: 40, failed: 40))
        XCTAssertFalse(AppModel.routeIsSettled(done: 40, total: 40, failed: 1))
        XCTAssertTrue(AppModel.routeIsSettled(done: 8, total: 40, failed: 2), "the pilot cancelled it")
    }

    // MARK: state-8 — expired after 'expires soon' was closed

    func testExpiryBringsTheDataBannerBack() {
        let m = AppModel()
        m.refreshDataCurrency(now: Date(timeIntervalSince1970: 1_000_000_000))
        m.dataCurrencyBannerDismissed = true
        let later = Date(timeIntervalSince1970: 4_000_000_000)
        m.refreshDataCurrency(now: later)
        XCTAssertEqual(m.staleDataSummary?.expired, true)
        XCTAssertFalse(m.dataCurrencyBannerDismissed)
        m.dataCurrencyBannerDismissed = true
        m.refreshDataCurrency(now: later.addingTimeInterval(86_400))
        XCTAssertTrue(m.dataCurrencyBannerDismissed, "the same expiry a day on is not news")
    }

    // MARK: state-9 — hazards follow the iPad's own GPS

    func testAHazardIsFoundWhenTheIPadsOwnGPSReachesIt() async {
        let m = AppModel()
        m.showHazards = true
        let fire = EONETEvent(id: "audit-fire", title: "Fire", category: .wildfires, updatedAt: Date(),
                              point: Coord(lat: bostonLat, lon: bostonLon), polygon: [], track: [])
        m.applyHazards([fire], snapshotAt: Date())
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(m.hazardAlert, "no position and no route, so nothing is near")
        deliver(location(), to: m.deviceLocation)
        let found = await eventually { m.hazardAlert?.vicinityHits.contains { $0.eventID == "audit-fire" } == true }
        XCTAssertTrue(found)
    }

    // MARK: state-10 — the radar window after a lost position

    func testLosingThePositionForgetsTheRadarCenter() async {
        let m = AppModel()
        m.radarStormCellsEnabled = true
        m.thermalSerious = false
        deliver(location(), to: m.deviceLocation)
        m.syncRadarCells()
        XCTAssertNotNil(m.lastRadarCellCenter)
        m.deviceLocation.stop()
        m.syncRadarCells()
        XCTAssertNil(m.lastRadarCellCenter, "or the next fix is 'too close' to hand to the service")
        deliver(location(), to: m.deviceLocation)
        let back = await eventually { m.lastRadarCellCenter != nil }
        XCTAssertTrue(back)
    }

    // MARK: state-11 — a plate that will not draw

    func testAPlateThatWillNotDrawSaysSo() throws {
        let m = AppModel()
        let proc = try XCTUnwrap(Procedures.forAirport("KBED").first { $0.category == .approach })
        let bad = FileManager.default.temporaryDirectory.appendingPathComponent("audit-bad-plate.pdf")
        try Data("%PDF not really".utf8).write(to: bad)
        defer { try? FileManager.default.removeItem(at: bad) }
        XCTAssertFalse(m.overlayPlate(proc, airport: "KBED", pdf: bad))
        XCTAssertNil(m.plateOverlay)
        XCTAssertNotNil(m.transientMessage)
    }

    // MARK: hazards-05 and expired cells

    private func cell(validUntil: Date, observedAt: Date) -> ConvectiveCell {
        ConvectiveCell(id: "audit-1", label: "Convective SIGMET 1C",
                       polygon: [Coord(lat: 42, lon: -72), Coord(lat: 42.3, lon: -72), Coord(lat: 42.3, lon: -71.6)],
                       topsFtMSL: 45_000, baseFtMSL: nil, observedAt: observedAt, validUntil: validUntil,
                       severity: nil, movingFromDeg: 270, motionKt: 45)
    }

    func testStormsStayDrawnWithoutAPosition() async {
        let m = AppModel()
        m.convectiveAlertsEnabled = true
        XCTAssertNil(m.presentPosition)
        let now = Date()
        m.applyConvective([cell(validUntil: now.addingTimeInterval(3600), observedAt: now)], snapshotAt: now)
        let drawn = await eventually { m.convectiveDrawCells.contains { $0.id == "audit-1" } }
        XCTAssertTrue(drawn, "losing GPS does not clear the sky")
        XCTAssertTrue(m.convectiveThreats.isEmpty)
    }

    func testAnExpiredStormStaysWhereItWasLastKnown() throws {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        let c = cell(validUntil: t.addingTimeInterval(3600), observedAt: t)
        let soon = t.addingTimeInterval(70 * 60), late = t.addingTimeInterval(5 * 3600)
        XCTAssertEqual(AppModel.heldAfterExpiry([c], now: soon), [c], "inside the grace it still moves")
        let held = try XCTUnwrap(AppModel.heldAfterExpiry([c], now: late).first, "it must not vanish")
        let drawn = ConvectiveCellDraw.ring(held, at: late)
        let limit = ConvectiveCellDraw.ring(c, at: t.addingTimeInterval(75 * 60))
        XCTAssertEqual(drawn.count, limit.count)
        for (a, b) in zip(drawn, limit) { XCTAssertLessThan(Geo.nmBetween(a, b), 0.1) }
        XCTAssertTrue(ConvectiveCellDraw.motionArrow(held, at: late).isEmpty)
    }

    // MARK: hazards-01, parse-3 — what the map says about its feeds

    func testAHazardFeedThatIsMissingFailedOrOldSaysSo() {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        func note(_ s: HazardFeedState, _ ageMin: Double?) -> String? {
            AppModel.hazardFeedNote("TFRs", state: s, updatedAt: ageMin.map { t.addingTimeInterval(-$0 * 60) },
                                    refresh: 30 * 60, now: t)
        }
        XCTAssertNil(note(.ok, 5))
        XCTAssertNil(note(.idle, 40), "a short pause is not worth a notice")
        XCTAssertEqual(note(.idle, 90), "TFRs from 1 h 30 min ago", "a paused feed reports no error")
        XCTAssertEqual(note(.idle, nil), "TFRs not loaded yet")
        XCTAssertNotNil(note(.loading(since: nil), nil))
        XCTAssertNotNil(note(.failed(since: nil, reason: "offline"), nil))
        XCTAssertNotNil(note(.partial(missing: ["6/0543"], since: nil), 1))
    }

    func testTheMapNamesOnlyTheHazardLayersThatAreOn() {
        let m = AppModel()
        m.showTFRs = false
        m.convectiveAlertsEnabled = true
        m.radarStormCellsEnabled = false
        let notes = m.hazardFeedNotes(now: Date().addingTimeInterval(48 * 3600))
        XCTAssertEqual(notes.count, 1)
        XCTAssertTrue(notes.first?.hasPrefix("Storm reports") == true)
    }

    // MARK: state-12 — minimums from a plate that arrives late

    func testAPlateThatLandsAfterActivationIsRead() async throws {
        let m = AppModel()
        let proc = try XCTUnwrap(CIFP.procedures(airport: "KBED").first { $0.kind == "IAP" && $0.ident == "R23" })
        m.plateBag.clearCache()
        m.activateApproach(proc, entry: .vectors)
        let appr = try XCTUnwrap(m.activeApproach)
        let chart = try XCTUnwrap(AppModel.plate(for: appr))
        XCTAssertNil(m.minima.result(for: chart))
        let url = try XCTUnwrap(PlateStore.localURL(chart))
        m.plateBag.clearCache()                         // the bag reports a change ...
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("%PDF not really".utf8).write(to: url) // ... and the plate is on disk when the model looks
        defer { try? FileManager.default.removeItem(at: url) }
        let read = await eventually { m.minima.result(for: chart) != nil }
        XCTAssertTrue(read)
    }
}
