import XCTest
import CoreLocation
@testable import ATCTranscribe

/// Whole flights and drives, second by second, through CoreLocation's own delegate method into the real model.
/// Each trace counts how many times the GPS banner OPENS.
///
/// A pilot reported the banner on whenever the signal got bad. So most of these are ordinary bad signals, and
/// the only right answer for them is none. The two at the end are real, and the right answer is one.
@MainActor
final class GPSAlertTraceTests: XCTestCase {

    /// One reading, or nil in a trace for a second with no fix. `north` and `east` are metres from the start.
    struct Reading {
        var north = 0.0
        var east = 0.0
        var accuracy = 6.0
        var speed = 60.0
        var course = 0.0
        var speedAccuracy = 0.5
        var altitude = 1500.0
        var verticalAccuracy: Double?
    }

    private let start = Coord(lat: 42.47, lon: -71.29)
    private var savedSwitch: Any?
    private var t0 = Date()

    override func setUp() {
        super.setUp()
        t0 = Date()
        savedSwitch = UserDefaults.standard.object(forKey: "atc.gps.alerts")
        UserDefaults.standard.removeObject(forKey: "atc.gps.alerts")
    }

    override func tearDown() {
        UserDefaults.standard.set(savedSwitch, forKey: "atc.gps.alerts")
        super.tearDown()
    }

    /// One for all. Each one made takes iOS a while to take down again, on the main thread: with one per fix, a later test
    /// waited minutes, and by then the app rightly refused its fixes as old.
    static let manager = CLLocationManager()

    static func deliver(_ r: Reading, at t: Date, to m: AppModel, from start: Coord) {
        let lat = start.lat + r.north / 111_320
        let lon = start.lon + r.east / (111_320 * cos(start.lat * .pi / 180))
        m.deviceLocation.locationManager(manager, didUpdateLocations: [
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon), altitude: r.altitude,
                       horizontalAccuracy: r.accuracy, verticalAccuracy: r.verticalAccuracy ?? min(r.accuracy * 1.5, 40),
                       course: r.course, courseAccuracy: 3, speed: r.speed, speedAccuracy: r.speedAccuracy,
                       timestamp: t)])
    }

    /// Fly `seconds` of a trace. Returns how many times the banner opened. The clock runs ahead of the real one,
    /// because the app refuses fixes from the past.
    @discardableResult
    private func fly(_ m: AppModel, seconds: Range<Int>, watched: (Int) -> Bool = { _ in true },
                     _ trace: (Int) -> Reading?) -> Int {
        var opened = 0
        var showing = m.showsGPSIntegrityBanner
        for s in seconds.prefix(7_200) where watched(s) {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            if let r = trace(s) { Self.deliver(r, at: now, to: m, from: start) }
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
            if m.showsGPSIntegrityBanner, !showing { opened += 1 }
            showing = m.showsGPSIntegrityBanner
        }
        return opened
    }

    /// The same numbers every run: a failing trace has to fail again when somebody looks.
    private struct Noise {
        private var x: UInt64
        init(_ seed: UInt64) { x = seed }
        mutating func next(_ range: ClosedRange<Double>) -> Double {
            x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Double(x >> 33) / Double(UInt32.max >> 1) * (range.upperBound - range.lowerBound)
        }
    }

    private func cruise(_ s: Int) -> Reading { Reading(north: Double(s) * 60) }

    // MARK: ordinary bad signals: no alert at all

    /// The wing over the iPad: 20 s of poor or missing fixes in every minute, for ten minutes.
    func testSteepTurnsNeverAlert() {
        var n = Noise(1)
        let opened = fly(AppModel(), seconds: 0..<600) { s in
            var r = self.cruise(s)
            guard s % 60 >= 40 else { return r }
            if s % 3 == 0 { return nil }
            r.accuracy = n.next(35...180)
            r.north += n.next(-60...60)
            r.speed += n.next(-6...6)
            r.speedAccuracy = 4
            return r
        }
        XCTAssertEqual(opened, 0)
    }

    /// An iPad put down on a lap, then in a bag: nothing at all for 20, 40, 60, 90 and 120 seconds.
    func testAnIPadShadedOnALapNeverAlerts() {
        for gap in [20, 40, 60, 90, 120] {
            let opened = fly(AppModel(), seconds: 0..<600) { s in
                (200..<(200 + gap)).contains(s) || (400..<(400 + gap)).contains(s) ? nil : self.cruise(s)
            }
            XCTAssertEqual(opened, 0, "\(gap) s without GPS, twice")
        }
    }

    func testOneWildReadingNeverAlerts() {
        for away in [600.0, 5_000, 80_000] {
            let opened = fly(AppModel(), seconds: 0..<400) { s in
                var r = self.cruise(s)
                if s == 200 { r.east = away }
                return r
            }
            XCTAssertEqual(opened, 0, "\(away) m away and back")
        }
    }

    /// The position is fine and the speed is not: 30 kt up or down from one second to the next.
    func testNoisySpeedNeverAlerts() {
        var n = Noise(2)
        let opened = fly(AppModel(), seconds: 0..<900) { s in
            var r = self.cruise(s)
            r.speed += n.next(-15...15)
            return r
        }
        XCTAssertEqual(opened, 0)
    }

    /// Half an hour of accuracy going anywhere between 20 and 500 m, and the position with it.
    func testHalfAnHourOfPoorAccuracyNeverAlerts() {
        var n = Noise(3)
        let opened = fly(AppModel(), seconds: 0..<1_800) { s in
            var r = self.cruise(s)
            r.accuracy = 260 + 240 * sin(Double(s) / 47) * cos(Double(s) / 13)
            r.north += n.next(-0.5...0.5) * r.accuracy
            r.east += n.next(-0.5...0.5) * r.accuracy
            return r
        }
        XCTAssertEqual(opened, 0)
    }

    /// Landed, taxied in, parked under a roof: coarse Wi-Fi fixes, then none.
    func testTaxiingIntoAHangarNeverAlerts() {
        let opened = fly(AppModel(), seconds: 0..<1_500) { s in
            if s < 200 { return self.cruise(s) }
            var r = Reading(north: 12_000 + Double(min(s, 400) - 200) * 6, speed: s < 400 ? 6 : 0, altitude: 45)
            if s >= 400 { r.accuracy = s % 3 == 0 ? 165 : 1_414; r.speed = -1; r.course = -1 }
            return s >= 900 ? nil : r
        }
        XCTAssertEqual(opened, 0)
    }

    /// The app is put away in flight for twenty minutes. It wakes to one long step, and then to a fix far away.
    func testComingBackToTheAppNeverAlerts() {
        for quiet in [0, 8, 40] {
            let opened = fly(AppModel(), seconds: 0..<1_800, watched: { $0 < 300 || $0 >= 1_500 }) { s in
                (300..<(1_500 + quiet)).contains(s) ? nil : self.cruise(s)
            }
            XCTAssertEqual(opened, 0, "the first fix \(quiet) s after coming back")
        }
    }

    /// A car on a highway, through a long tunnel and a longer one.
    func testDrivingThroughATunnelNeverAlerts() {
        let opened = fly(AppModel(), seconds: 0..<1_200) { s in
            if (200..<290).contains(s) || (500..<740).contains(s) { return nil }
            return Reading(north: Double(s) * 31, speed: 31, altitude: 45)
        }
        XCTAssertEqual(opened, 0)
    }

    func testAColdStartNeverAlerts() {
        let steps: [Double] = [3_000, 1_414, 1_414, 800, 165, 165, 65, 48, 30, 12]
        let opened = fly(AppModel(), seconds: 0..<600) { s in
            if s < 20 { return nil }
            let accuracy = (s - 20) / 6 < steps.count ? steps[(s - 20) / 6] : 5
            return Reading(north: accuracy > 100 ? accuracy * 0.7 : 0, accuracy: accuracy,
                           speed: accuracy > 60 ? -1 : 0, course: -1, altitude: 45)
        }
        XCTAssertEqual(opened, 0)
    }

    /// Coarse for five minutes, and then the satellites put it three kilometres away, where it stays.
    func testACorrectionAfterAPoorSpellNeverAlerts() {
        let opened = fly(AppModel(), seconds: 0..<900) { s in
            var r = self.cruise(s)
            if (200..<500).contains(s) { r.accuracy = 400; r.east = 3_000 }
            return r
        }
        XCTAssertEqual(opened, 0)
    }

    // MARK: the real thing: one alert

    /// Six minutes with nothing at all, in cruise, under a good sky. The words get firmer; the banner opens once.
    func testALongLossInCruiseAlertsOnce() {
        let m = AppModel()
        XCTAssertEqual(fly(m, seconds: 0..<240) { self.cruise($0) }, 0)
        XCTAssertEqual(fly(m, seconds: 240..<360) { _ in nil }, 0, "two minutes: only the bar says so")
        XCTAssertEqual(fly(m, seconds: 360..<600) { _ in nil }, 1)
        XCTAssertTrue(m.showsGPSIntegrityBanner)
        XCTAssertEqual(m.gpsThreat.threat, .jamming, "five minutes under a good sky may be said to be odd")
        XCTAssertEqual(fly(m, seconds: 600..<700) { self.cruise($0) }, 0)
        XCTAssertFalse(m.showsGPSIntegrityBanner, "GPS is back")
        XCTAssertEqual(fly(m, seconds: 700..<900) { _ in nil }, 0, "and the next dip is not news")
    }

    /// The position steps two miles aside and flies on from there, smooth and with a perfect accuracy.
    func testATrackThatMovedAndStayedAlertsOnce() {
        let m = AppModel()
        let opened = fly(m, seconds: 0..<900) { s in
            var r = self.cruise(s)
            if (200..<500).contains(s) { r.east = 3_700 }
            return r
        }
        XCTAssertEqual(opened, 1, "at the step, and not again on the way back")
        XCTAssertFalse(m.showsGPSIntegrityBanner)
    }
}
