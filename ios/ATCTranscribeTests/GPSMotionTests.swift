import XCTest
import CoreLocation
import SwiftUI
@testable import ATCTranscribe

/// The parts under the GPS alerts, on their own: is it moving, was it a step, and what the words say.
final class GPSMotionTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func fix(_ s: Double, north: Double = 0, east: Double = 0, accuracy: Double = 6, speed: Double? = nil,
                     course: Double? = nil, altitude: Double? = nil) -> DeviceFix {
        var f = DeviceFix(coord: Coord(lat: 42 + north / 111_320, lon: -71 + east / 82_700), altitudeMSLm: altitude,
                          groundSpeedMps: speed, courseDeg: course, horizontalAccuracyM: accuracy)
        f.timestamp = t0.addingTimeInterval(s)
        f.verticalAccuracyM = altitude == nil ? nil : 5
        return f
    }

    // MARK: moving

    func testNoSpeedIsNotParked() {
        var m = GPSMotion()
        XCTAssertNil(m.isMoving)
        m.note(fix(0, speed: 60), movingMps: 2.5)
        for s in 1...600 { m.note(fix(Double(s), north: Double(s) * 60, accuracy: 500), movingMps: 2.5) }
        XCTAssertEqual(m.isMoving, true, "ten minutes of fixes that get somewhere")
        var circling = GPSMotion()
        circling.note(fix(0, speed: 60), movingMps: 2.5)
        for s in 1...600 {
            let a = Double(s) * 3 * .pi / 180
            circling.note(fix(Double(s), north: 1_150 * sin(a), east: 1_150 * (1 - cos(a)), accuracy: 200), movingMps: 2.5)
        }
        XCTAssertEqual(circling.isMoving, true, "a standard-rate turn, over and over")
    }

    func testUnderARoofItHasStopped() {
        var m = GPSMotion()
        m.note(fix(0, speed: 6), movingMps: 2.5)
        for s in 1...200 {
            m.note(fix(Double(s), north: s % 2 == 0 ? 90 : -90, accuracy: s % 3 == 0 ? 165 : 1_414), movingMps: 2.5)
        }
        XCTAssertEqual(m.isMoving, false)
    }

    /// An iPad with no GPS: one Wi-Fi position on the ramp, and nothing after it. Nobody can say it is parked.
    func testAPlaceWithNoSpeedEverIsNotCurrentForEver() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(0, accuracy: 65))
        XCTAssertFalse(m.tick(now: t0.addingTimeInterval(120)).isFixStale)
        XCTAssertTrue(m.tick(now: t0.addingTimeInterval(301)).isFixStale)
        let parked = GPSIntegrityMonitor()
        parked.ingest(fix(0, speed: 0))
        parked.ingest(fix(1, accuracy: 65))
        XCTAssertFalse(parked.tick(now: t0.addingTimeInterval(7_200)).isFixStale, "this one was seen standing still")
    }

    // MARK: numbers

    func testBlanksAreFilledAndSaidToBeOld() {
        var k = GPSKnownNumbers()
        k.note(fix(0, speed: 60, course: 10, altitude: 1_500), movingMps: 2.5)
        let bare = GPSReadout.merge(stratux: nil, device: fix(20, accuracy: 200))
        let r = k.filling(bare, at: t0.addingTimeInterval(20), isMoving: true)
        XCTAssertEqual(r.altitudeFtMSL ?? 0, 4_921, accuracy: 1)
        XCTAssertEqual(r.oldAltitudeAt, t0)
        XCTAssertTrue(r.isSpeedOld)
        XCTAssertTrue(r.isTrackOld)
        let parked = k.filling(bare, at: t0.addingTimeInterval(20), isMoving: false)
        XCTAssertNil(parked.groundSpeedKt, "standing still, the blank is the truth")
        XCTAssertNil(parked.trackDeg)
        let late = k.filling(bare, at: t0.addingTimeInterval(601), isMoving: true)
        XCTAssertNil(late.altitudeFtMSL, "ten minutes on, it says nothing about now")
        let whole = GPSReadout.merge(stratux: nil, device: fix(20, speed: 50, course: 20, altitude: 1_000))
        XCTAssertEqual(k.filling(whole, at: t0.addingTimeInterval(20), isMoving: true), whole)
    }

    // MARK: a step

    /// Cruise, then `after` from second 100 on. Returns whether a displacement was confirmed, and how far.
    private func displaced(speed: Double = 60, _ after: (Double) -> DeviceFix?) -> Double? {
        let m = GPSIntegrityMonitor()
        for s in 0..<100 { m.ingest(fix(Double(s), north: Double(s) * speed, speed: speed, course: 0)) }
        var found: Double?
        for s in 100..<160 {
            if let f = after(Double(s)) { m.ingest(f) }
            found = found ?? m.assessment.displacedM
        }
        return found
    }

    func testAStepIsConfirmedHoweverTheFalseTrackMoves() throws {
        let aside = displaced { self.fix($0, north: $0 * 60, east: 3_700, speed: 60, course: 0) }
        XCTAssertEqual(try XCTUnwrap(aside), 3_700, accuracy: 150)
        XCTAssertNotNil(displaced { self.fix($0, north: $0 * 60 - 3_700, speed: 60, course: 0) }, "two miles behind")
        XCTAssertNotNil(displaced { self.fix($0, east: 9_000, speed: 0) }, "standing still")
        XCTAssertNotNil(displaced { self.fix($0, east: 9_000) }, "with no speed at all")
        XCTAssertNotNil(displaced { self.fix($0, north: $0 * 60, east: 3_700, accuracy: Int($0) % 9 == 0 ? 45 : 6, speed: 60, course: 0) },
                        "one coarse fix now and then does not hide it")
    }

    func testAShortExcursionIsNotAStepEvenThroughATurn() {
        for away in [1, 5, 15, 25] {
            XCTAssertNil(displaced { s in
                let t = s - 100
                if t < Double(away) { return self.fix(s, north: 40_000, speed: 60, course: 0) }
                return self.fix(s, north: 6_000 + 600, east: t * 60 - 400, speed: 60, course: 90)
            }, "\(away) s away, back on a new heading")
        }
    }

    /// The way back from a step ends the doubt. It is not a second step.
    func testTheWayBackEndsTheDoubt() {
        let m = GPSIntegrityMonitor()
        for s in 0..<560 {
            m.ingest(fix(Double(s), north: Double(s) * 60, east: (100..<250).contains(s) ? 3_700 : 0, speed: 60, course: 0))
            if s == 200 { XCTAssertEqual(m.assessment.state, .suspect) }
            if s == 500 { XCTAssertEqual(m.assessment.state, .degraded, "it has to hold for five minutes") }
        }
        XCTAssertEqual(m.assessment.state, .nominal)
        XCTAssertNil(m.assessment.displacedM)
    }

    /// Looking at another app for a moment must not turn a false position into a good one.
    func testAGlanceAwayKeepsAConfirmedStep() {
        let m = GPSIntegrityMonitor()
        for s in 0..<150 {
            m.ingest(fix(Double(s), north: Double(s) * 60, east: s >= 100 ? 3_700 : 0, speed: 60, course: 0))
        }
        XCTAssertEqual(m.assessment.state, .suspect)
        m.pause(now: t0.addingTimeInterval(150))
        XCTAssertEqual(m.ingest(fix(155, north: 155 * 60, east: 3_700, speed: 60, course: 0)).state, .suspect)
    }

    /// A signal that leaps about all the time still leaves a track.
    func testTheRecorderIsNeverHeldForMoreThanAMinute() {
        let m = GPSIntegrityMonitor()
        var held = 0, longest = 0
        for s in 0..<600 {
            m.ingest(fix(Double(s), north: Double(s) * 60, east: s % 4 < 2 ? 0 : 2_000 + Double(s) * 10, accuracy: 50, speed: 60, course: 0))
            held = m.assessment.isJumpUnproven ? held + 1 : 0
            longest = max(longest, held)
        }
        XCTAssertGreaterThan(longest, 0)
        XCTAssertLessThanOrEqual(longest, 61)
    }

    // MARK: words

    func testTheBannerDoesNotDenyFixesThatAreComingIn() {
        let lost = GPSBannerContent.alert(.lost), odd = GPSBannerContent.alert(.interference)
        XCTAssertTrue(lost.detail(displacedM: nil).contains("keeps the last position"))
        XCTAssertEqual(lost.detail(displacedM: nil, roughM: 1_414),
                       "Only rough positions are coming in, good to about 0.8 NM. The app keeps using them.")
        XCTAssertTrue(odd.detail(displacedM: nil).hasPrefix("No GPS for over 5 minutes"))
        XCTAssertTrue(odd.detail(displacedM: nil, roughM: 1_414).hasPrefix("Only rough positions for over 5 minutes"))
    }
}

/// The same, as the app says it.
@MainActor
final class GPSWordsInTheAppTests: XCTestCase {

    private let start = Coord(lat: 42.40, lon: -71.29)
    private var savedSwitch: Any?

    override func setUp() {
        super.setUp()
        savedSwitch = UserDefaults.standard.object(forKey: "atc.gps.alerts")
        UserDefaults.standard.removeObject(forKey: "atc.gps.alerts")
    }

    override func tearDown() {
        UserDefaults.standard.set(savedSwitch, forKey: "atc.gps.alerts")
        super.tearDown()
    }

    private func fly(_ m: AppModel, _ t0: Date, _ seconds: Range<Int>, _ trace: (Int) -> GPSAlertTraceTests.Reading?) {
        for s in seconds {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            if let r = trace(s) { GPSAlertTraceTests.deliver(r, at: now, to: m, from: start) }
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
        }
    }

    func testRoughFixesAreUsedAndSaidToBeRough() {
        let m = AppModel(), t0 = Date()
        fly(m, t0, 0..<120) { .init(north: Double($0) * 60) }
        XCTAssertNil(m.gpsRoughM)
        fly(m, t0, 120..<300) { .init(north: Double($0) * 60, accuracy: 1_414, speed: -1, course: -1, verticalAccuracy: -1) }
        XCTAssertEqual(m.gpsAlert, .lost)
        XCTAssertFalse(m.presentPositionIsOld)
        XCTAssertEqual(m.gpsRoughM ?? 0, 1_414, accuracy: 0.1)
    }

    func testDirectToSaysWhereItStarts() {
        let m = AppModel(), t0 = Date()
        fly(m, t0, 0..<60) { .init(north: Double($0) * 60) }
        XCTAssertEqual(m.directToNote("KBOS"),
                       "Draws a direct course from your present position to KBOS and clears intermediate waypoints.")
        fly(m, t0, 60..<362) { _ in nil }
        XCTAssertEqual(m.directToNote("KBOS"),
                       "Draws a direct course from your last GPS position, 5 min old, to KBOS and clears intermediate waypoints.")
    }

    func testAHeightFromBeforeIsNeverOnPath() {
        let m = AppModel(), t0 = Date()
        fly(m, t0, 0..<60) { .init(north: Double($0) * 60) }
        fly(m, t0, 60..<80) { .init(north: Double($0) * 60, accuracy: 6, verticalAccuracy: -1) }
        XCTAssertEqual(m.profileFixMark, .noAltitude(age: "20 s"))
        XCTAssertTrue(m.gpsReadout.isAltitudeOld)
        XCTAssertNil(m.currentBreadcrumbFix()?.altFt, "the recorder logs what was measured")
    }

    /// Pictures, kept with the results: the longest banner on a phone, and a bar with some numbers from before.
    func testTheOldNumbersAndTheRoughBannerAreDrawn() throws {
        let m = AppModel(), t0 = Date()
        fly(m, t0, 0..<60) { .init(north: Double($0) * 60) }
        fly(m, t0, 60..<80) { .init(north: Double($0) * 60, accuracy: 60, speed: -1, course: -1, verticalAccuracy: -1) }
        let banner = VStack(spacing: 12) {
            ForEach([GPSAlert.lost, .interference], id: \.rawValue) {
                GPSIntegrityBanner(content: .alert($0), roughM: 1_414, palette: m.palette)
            }
        }.frame(width: 390)
        let views: [(String, AnyView)] = [("rough-banner", AnyView(banner)),
                                          ("old-numbers-bar", AnyView(GPSBottomBar().environmentObject(m).frame(width: 900)))]
        for (name, view) in views {
            let renderer = ImageRenderer(content: view.background(Color.black))
            renderer.scale = 2
            let shot = XCTAttachment(image: try XCTUnwrap(renderer.uiImage, name))
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    /// Refused in Settings while the app was away, and only seen when it starts again.
    func testARefusalSeenAtTheStartForgetsThePlace() {
        let d = DeviceLocation()
        d.locationManager(CLLocationManager(), didUpdateLocations: [
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 42.4, longitude: -71.3), altitude: 1500,
                       horizontalAccuracy: 8, verticalAccuracy: 8, course: 90, speed: 60, timestamp: Date())])
        d.pause()
        d.start(status: .denied)
        XCTAssertNil(d.coord)
        XCTAssertEqual(d.integrity.state, .unknown)
    }
}
