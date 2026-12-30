import XCTest
import CoreLocation
import SwiftUI
@testable import ATCTranscribe

/// Closing and silencing the GPS banner, what the quiet words say, and the rules behind each alert.
@MainActor
final class GPSAlertSilenceTests: XCTestCase {

    private let start = Coord(lat: 42.47, lon: -71.29)
    private var saved: [String: Any?] = [:]
    private var t0 = Date()

    override func setUp() {
        super.setUp()
        t0 = Date()
        for k in ["atc.gps.alerts", "atc.gps.preciseNoteClosed"] {
            saved[k] = UserDefaults.standard.object(forKey: k)
            UserDefaults.standard.removeObject(forKey: k)
        }
    }

    override func tearDown() {
        for (k, v) in saved { UserDefaults.standard.set(v, forKey: k) }
        super.tearDown()
    }

    /// Fly north from `from` to `to`, with fixes or without. Returns how often the banner opened.
    @discardableResult
    private func fly(_ m: AppModel, _ seconds: Range<Int>, gps: Bool, east: Double = 0) -> Int {
        var opened = 0
        var showing = m.showsGPSIntegrityBanner
        for s in seconds.prefix(7_200) {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            if gps { GPSAlertTraceTests.deliver(.init(north: Double(s) * 60, east: east), at: now, to: m, from: start) }
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
            if m.showsGPSIntegrityBanner, !showing { opened += 1 }
            showing = m.showsGPSIntegrityBanner
        }
        return opened
    }

    private func word(_ m: AppModel) -> String {
        GPSStatusText.word(m.gpsReadout, state: m.gpsIntegrity.state, isApproximate: m.gpsIntegrity.isApproximate,
                           now: m.gpsClock())
    }

    // MARK: Silence

    func testSilenceLastsThroughRecoveryAndEverythingAfterIt() {
        let m = AppModel()
        fly(m, 0..<120, gps: true)
        XCTAssertEqual(fly(m, 120..<280, gps: false), 1)
        m.silenceGPSAlerts()
        XCTAssertFalse(m.showsGPSIntegrityBanner)
        XCTAssertEqual(fly(m, 280..<600, gps: false), 0, "not for possible interference either")
        XCTAssertEqual(m.gpsAlert, .interference, "it is still known, only not said")
        XCTAssertEqual(word(m), "No GPS 8 min", "and the bar still tells the truth")
        XCTAssertEqual(fly(m, 600..<1_300, gps: true), 0)
        XCTAssertEqual(word(m), "Good")
        XCTAssertEqual(fly(m, 1_300..<1_400, gps: true, east: 3_700), 0, "nor for a position that moved")
        XCTAssertEqual(word(m), "GPS doubtful")
        fly(m, 1_400..<1_700, gps: true, east: 3_700)
        XCTAssertEqual(fly(m, 1_700..<2_100, gps: false), 0)
        XCTAssertNotNil(m.presentPosition)
    }

    func testTurningAlertsBackOnShowsWhatIsStillWrong() {
        let m = AppModel()
        fly(m, 0..<120, gps: true)
        fly(m, 120..<280, gps: false)
        m.silenceGPSAlerts()
        m.turnGPSAlertsOn()
        XCTAssertTrue(m.showsGPSIntegrityBanner)
    }

    func testTheSettingIsKept() {
        let m = AppModel()
        m.gpsAlertsEnabled = false
        let later = AppModel()
        XCTAssertFalse(later.gpsAlertsOn, "off for good, not for this run of the app")
        fly(later, 0..<120, gps: true)
        XCTAssertEqual(fly(later, 120..<600, gps: false), 0)
        later.turnGPSAlertsOn()
        XCTAssertTrue(AppModel().gpsAlertsOn)
    }

    /// Silence is for one flight. A new run of the app starts with alerts on, and so does one put away overnight.
    func testSilenceEndsWithTheFlight() {
        let m = AppModel()
        m.silenceGPSAlerts()
        XCTAssertTrue(AppModel().gpsAlertsOn)
        m.handleScenePhase(.background)
        m.gpsClock = { Date().addingTimeInterval(3600) }
        m.handleScenePhase(.active)
        XCTAssertFalse(m.gpsAlertsOn, "an hour away is the same flight")
        m.handleScenePhase(.background)
        m.gpsClock = { Date().addingTimeInterval(9 * 3600) }
        m.handleScenePhase(.active)
        XCTAssertTrue(m.gpsAlertsOn)
        m.handleScenePhase(.background)
    }

    // MARK: Close

    func testClosingALossDoesNotNag() {
        let m = AppModel()
        fly(m, 0..<120, gps: true)
        XCTAssertEqual(fly(m, 120..<280, gps: false), 1)
        m.dismissGPSIntegrityBanner()
        XCTAssertFalse(m.showsGPSIntegrityBanner)
        XCTAssertTrue(m.gpsAlertsOn, "closed, not silenced")
        var s = 280
        for _ in 0..<5 {                                  // five more dips, each long enough to alert by itself
            XCTAssertEqual(fly(m, s..<(s + 60), gps: true), 0)
            XCTAssertEqual(fly(m, (s + 60)..<(s + 240), gps: false), 0)
            s += 240
        }
    }

    func testOnlySomethingWorseOpensItAgainAndOnce() {
        let m = AppModel()
        fly(m, 0..<120, gps: true)
        fly(m, 120..<280, gps: false)
        m.dismissGPSIntegrityBanner()
        XCTAssertEqual(fly(m, 280..<480, gps: false), 1, "possible interference is news")
        XCTAssertEqual(m.gpsBanner, .alert(.interference))
        m.dismissGPSIntegrityBanner()
        XCTAssertEqual(fly(m, 480..<1_500, gps: false), 0)
    }

    func testTenSteadyMinutesMakeTheNextLossNews() {
        let m = AppModel()
        fly(m, 0..<120, gps: true)
        fly(m, 120..<280, gps: false)
        m.dismissGPSIntegrityBanner()
        fly(m, 280..<900, gps: true)
        XCTAssertEqual(fly(m, 900..<1_100, gps: false), 1)
    }

    // MARK: Precise Location

    func testThePreciseLocationNoteIsSaidOnce() {
        func blurred(_ m: AppModel) {
            m.deviceLocation.precisionChanged(to: .reducedAccuracy)
            GPSAlertTraceTests.deliver(.init(accuracy: 4_000, speed: -1, course: -1), at: Date(), to: m, from: start)
        }
        let m = AppModel()
        blurred(m)
        XCTAssertEqual(m.gpsBanner, .preciseLocationOff)
        XCTAssertEqual(word(m), "GPS approx.")
        m.dismissGPSIntegrityBanner()
        XCTAssertNil(m.gpsBanner)
        let nextRun = AppModel()
        blurred(nextRun)
        XCTAssertNil(nextRun.gpsBanner)
        XCTAssertNotNil(nextRun.presentPosition, "a blurred position is still a position")
    }

    // MARK: Stratux

    private func stratux(_ north: Double) -> StratuxGPS {
        StratuxGPS(coordinate: Coord(lat: start.lat + north / 111_320, lon: start.lon), fixQuality: 2, satellites: 9,
                   altMSLft: 4_900, groundSpeedKt: 116, trackDeg: 0)
    }

    /// The box dies in cruise and the iPad has GPS of its own: the airplane goes on, and nobody is warned.
    func testAStratuxThatDropsBesideADeviceFixNeverAlerts() {
        let m = AppModel()
        var opened = 0
        for s in 0..<900 {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            if s < 300 { m.ingestStratuxGPS(stratux(Double(s) * 60)) } else if s == 300 { m.ingestStratuxGPS(nil) }
            GPSAlertTraceTests.deliver(.init(north: Double(s) * 60), at: now, to: m, from: start)
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
            if m.showsGPSIntegrityBanner { opened += 1 }
            XCTAssertFalse(m.presentPositionIsOld)
        }
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(m.gpsReadout.source, .device)
    }

    /// An iPad with no GPS of its own had one Wi-Fi fix on the ramp. The last known position is the Stratux one.
    func testAStratuxThatDropsAloneLeavesItsLastPosition() throws {
        let m = AppModel()
        GPSAlertTraceTests.deliver(.init(accuracy: 65, speed: -1, course: -1), at: t0, to: m, from: start)
        for s in 0..<300 {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            m.ingestStratuxGPS(stratux(Double(s) * 60))
        }
        m.ingestStratuxGPS(nil)
        m.gpsClock = { [t0] in t0.addingTimeInterval(420) }
        m.refreshGPSStatus()
        let here = try XCTUnwrap(m.presentPosition)
        XCTAssertGreaterThan(here.lat, start.lat + 0.1, "not back at the departure airport")
        XCTAssertTrue(m.presentPositionIsOld)
        XCTAssertEqual(word(m), "No GPS 2 min")
        XCTAssertEqual(m.gpsLastKnownAge, "2 min")
        XCTAssertTrue(m.isAircraftMoving, "a Wi-Fi fix from the ramp is not a landing")
        XCTAssertEqual(m.lastPositionNote(), "Last GPS position 2 min ago")
    }

    // MARK: the app put away and brought back

    func testTheLastPositionIsStillThereAfterTheBackgroundMarkedOld() {
        let d = DeviceLocation()
        d.locationManager(CLLocationManager(), didUpdateLocations: [
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 42.47, longitude: -71.29), altitude: 1500,
                       horizontalAccuracy: 8, verticalAccuracy: 8, course: 90, speed: 60, timestamp: Date())])
        d.pause()
        XCTAssertFalse(d.isRunning)
        XCTAssertNotNil(d.coord)
        XCTAssertNotNil(d.lastFix)
        XCTAssertNil(d.fix, "and nothing about it is current")
        XCTAssertTrue(d.integrity.isFixStale)
    }

    // MARK: how it is drawn

    func testAPoorFixIsNeverOnPath() {
        let p = AppTheme.cockpit.palette
        typealias V = ApproachProfileView
        XCTAssertEqual(V.color(deviationFt: 20, mark: .good, p), p.good)
        XCTAssertNotEqual(V.color(deviationFt: 20, mark: .poor, p), p.good)
        XCTAssertNotEqual(V.color(deviationFt: 20, mark: .old(age: "2 min"), p), p.good)
        XCTAssertEqual(V.color(deviationFt: 900, mark: .poor, p), p.bad, "far off is still far off")
        XCTAssertNotNil(V.FixMark.poor.note)
        XCTAssertNotEqual(V.color(deviationFt: 20, mark: .noAltitude(age: "20 s"), p), p.good)
        XCTAssertEqual(V.FixMark.noAltitude(age: "20 s").note, "No GPS altitude. The height shown is from 20 s ago.")
        XCTAssertNotNil(V.FixMark.noAltitude(age: nil).note, "a missing airplane is explained")
        XCTAssertEqual(V.FixMark.old(age: "2 min").note, "No GPS. This is where you were 2 min ago.")
    }

    /// The pictures are kept with the test results: what an approach looks like on good, poor and lost GPS.
    func testTheProfileIsDrawnInEveryMark() throws {
        let profile = ApproachProfile(
            stations: [.init(fix: "MILTT", distanceToThresholdNm: 5.1,
                             constraint: LegConstraint(altDesc: "+", alt: "01700", alt2: "", speedLimitKt: nil,
                                                       verticalAngleDeg: nil, rnpNm: nil), role: .finalApproachFix),
                       .init(fix: "RW04R", distanceToThresholdNm: 0, constraint: nil, role: .missedApproachPoint)],
            descentAngleDeg: 3.0, thresholdCrossingAltFt: 69, thresholdElevFt: 18, airport: "KBOS",
            approachName: "ILS or LOC RWY 4R", hasVerticalGuidance: true, outerCoord: start)
        let m = AppModel()
        for (name, mark) in [("good", ApproachProfileView.FixMark.good), ("poor", .poor), ("old", .old(age: "2 min")),
                             ("no-altitude", .noAltitude(age: "20 s"))] {
            let view = ApproachProfileView(profile: profile, position: .init(distanceNm: 3, altitudeFtMSL: 1_030,
                                                                             deviationFt: 6, insideFAF: true),
                                           fixMark: mark, terrain: []).environmentObject(m).frame(width: 390)
            let renderer = ImageRenderer(content: view.background(Color.black))
            renderer.scale = 2
            let shot = XCTAttachment(image: try XCTUnwrap(renderer.uiImage, name))
            shot.name = "profile-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    func testTheProfileKeepsItsMark() {
        let m = AppModel()
        fly(m, 0..<120, gps: true)
        XCTAssertEqual(m.profileFixMark, .good)
        fly(m, 120..<250, gps: false)
        XCTAssertEqual(m.profileFixMark, .old(age: "2 min"))
    }

    /// The bar has room for about this much beside the numbers on the smallest phone.
    func testEveryStatusWordIsShort() {
        var r = GPSReadout.none
        r.source = .device; r.isLastKnown = true; r.at = t0
        for age in [5.0, 59, 61, 3_599, 3_600, 86_400, 1e12] {
            let w = GPSStatusText.word(r, state: .unreliable, isApproximate: false, now: t0.addingTimeInterval(age))
            XCTAssertLessThanOrEqual(w.count, 18, w)
        }
        XCTAssertEqual(GPSStatusText.age(since: t0, now: t0.addingTimeInterval(-5)), "0 s", "a clock set back")
    }

    func testTheBarsAreNeverBetterThanTheColour() {
        var r = GPSReadout.none
        r.source = .device; r.fixQuality = .excellent
        XCTAssertEqual(GPSStatusText.quality(r, state: .nominal), .excellent)
        XCTAssertEqual(GPSStatusText.quality(r, state: .degraded), .fair)
        XCTAssertEqual(GPSStatusText.word(r, state: .degraded, isApproximate: false, now: t0), "Fair")
        XCTAssertEqual(GPSStatusText.quality(r, state: .suspect), .poor)
        r.isLastKnown = true
        XCTAssertEqual(GPSStatusText.quality(r, state: .nominal), .none)
    }
}

/// The rules on their own, without a model.
final class GPSAlertPolicyTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func live(_ s: Int, kt: Double? = 116, agl: Double? = 3000, own: Bool = true) -> GPSAlertPolicy.Live {
        .init(at: t0.addingTimeInterval(Double(s)), speedKt: kt, aboveGroundFt: agl, isOwnReceiver: own)
    }

    private func run(_ p: inout GPSAlertPolicy, _ range: Range<Int>, sky: Bool = true, displaced: Bool = false,
                     _ fix: (Int) -> GPSAlertPolicy.Live?) {
        for s in range { p.update(live: fix(s), goodSky: sky, displaced: displaced, now: t0.addingTimeInterval(Double(s))) }
    }

    func testTheTimesOfEachAlert() {
        var p = GPSAlertPolicy()
        run(&p, 0..<61) { self.live($0) }                                     // the last fix is at 60 s
        run(&p, 61..<209) { _ in nil }
        XCTAssertNil(p.current)
        run(&p, 209..<212) { _ in nil }
        XCTAssertEqual(p.current, .lost)
        run(&p, 212..<359) { _ in nil }
        XCTAssertEqual(p.current, .lost)
        run(&p, 359..<362) { _ in nil }
        XCTAssertEqual(p.current, .interference)
    }

    func testInterferenceIsNotSaidWithoutTheEvidence() {
        for (sky, own) in [(false, true), (true, false)] {
            var p = GPSAlertPolicy()
            run(&p, 0..<60, sky: sky) { self.live($0, own: own) }
            run(&p, 60..<900, sky: sky) { _ in nil }
            XCTAssertEqual(p.current, .lost, "sky \(sky), own receiver \(own)")
        }
    }

    func testNothingIsSaidUnlessItWasFlying() {
        let cases: [(Double?, Double?)] = [(0, 0), (12, 0), (56, 0), (80, nil), (nil, nil), (nil, 3000), (0, 3000)]
        for (kt, agl) in cases {
            var p = GPSAlertPolicy()
            run(&p, 0..<120) { self.live($0, kt: kt, agl: agl) }
            run(&p, 120..<900) { _ in nil }
            XCTAssertNil(p.current, "\(String(describing: kt)) kt at \(String(describing: agl)) ft")
            run(&p, 900..<960, displaced: true) { self.live($0, kt: kt, agl: agl) }
            XCTAssertNil(p.current)
        }
    }

    /// Coming down through the height limit with a few odd readings does not end the flight, and landing does.
    func testALandingEndsTheFlight() {
        var p = GPSAlertPolicy()
        run(&p, 0..<60) { self.live($0) }
        run(&p, 60..<75) { self.live($0, kt: 12, agl: 0) }
        run(&p, 75..<600) { _ in nil }
        XCTAssertNil(p.current)
    }

    /// Slow and high, fast and low, or with no speed for a while: each is still a flight.
    func testNothingButALandingEndsTheFlight() {
        let cases: [(Double?, Double?)] = [(40, 4_700), (5, 1_500), (116, 410), (116, -80), (60, 200), (nil, nil), (nil, 200)]
        for (kt, agl) in cases {
            var p = GPSAlertPolicy()
            run(&p, 0..<60) { self.live($0) }
            run(&p, 60..<400) { self.live($0, kt: kt, agl: agl) }
            run(&p, 400..<600) { _ in nil }
            XCTAssertEqual(p.current, .lost, "\(String(describing: kt)) kt at \(String(describing: agl)) ft")
        }
        // No speed, and not getting anywhere either: parked under a roof.
        var parked = GPSAlertPolicy()
        run(&parked, 0..<60) { self.live($0) }
        run(&parked, 60..<120) { s in var l = self.live(s, kt: nil, agl: nil); l.isStill = true; return l }
        run(&parked, 120..<600) { _ in nil }
        XCTAssertNil(parked.current)
    }

    /// The false position says "standing at an airport". That may not end the flight it is hiding.
    func testAFalsePositionCannotEndTheFlight() {
        var p = GPSAlertPolicy()
        run(&p, 0..<60) { self.live($0) }
        for s in 60..<90 { p.update(live: live(s, kt: 0, agl: 0), goodSky: true, displaced: false, unproven: true, now: t0.addingTimeInterval(Double(s))) }
        run(&p, 90..<95, displaced: true) { self.live($0, kt: 0, agl: 0) }
        XCTAssertEqual(p.current, .falsePosition)
        p.close()
        run(&p, 95..<1_500, displaced: true) { self.live($0) }
        run(&p, 1_500..<2_000) { self.live($0) }
        run(&p, 2_000..<2_100, displaced: true) { self.live($0) }
        XCTAssertNil(p.current, "time spent displaced is not steady GPS")
    }

    func testOneGoodFixDoesNotBlinkTheBanner() {
        var p = GPSAlertPolicy()
        run(&p, 0..<60) { self.live($0) }
        run(&p, 60..<230) { _ in nil }
        XCTAssertEqual(p.current, .lost)
        run(&p, 230..<235) { self.live($0) }
        XCTAssertEqual(p.current, .lost, "five seconds is not a recovery")
        run(&p, 235..<245) { self.live($0) }
        XCTAssertNil(p.current)
    }
}
