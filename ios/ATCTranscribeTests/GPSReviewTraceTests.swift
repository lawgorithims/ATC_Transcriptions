import XCTest
import CoreLocation
@testable import ATCTranscribe

/// The cases a review of the GPS alerts found, each flown second by second through the real model.
///
/// Half of them are a real loss or a false position that nobody was told about, because the last good fix, or
/// the first false one, came without a speed or a course. The other half are alerts for ordinary bad signals.
@MainActor
final class GPSReviewTraceTests: XCTestCase {

    typealias Reading = GPSAlertTraceTests.Reading

    private let start = Coord(lat: 42.40, lon: -71.29)
    private var saved: [String: Any?] = [:]
    private static let off = ["atc.autoPackBag", "atc.map.hazards", "atc.map.tfrs", "atc.alert.convective",
                              "atc.alert.radarcells"]
    private var t0 = Date()

    override func setUp() {
        super.setUp()
        t0 = Date()
        FlightPlan.clear()
        AppModel.hazardCacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gps-review-\(UUID().uuidString)")
        for k in Self.off + ["atc.gps.alerts"] { saved[k] = UserDefaults.standard.object(forKey: k) }
        for k in Self.off { UserDefaults.standard.set(false, forKey: k) }            // keep off the network
        UserDefaults.standard.removeObject(forKey: "atc.gps.alerts")
    }

    override func tearDown() {
        AppModel.hazardCacheDirectory = nil
        for (k, v) in saved { UserDefaults.standard.set(v, forKey: k) }
        FlightPlan.clear()
        super.tearDown()
    }

    private func paused() -> AppModel {
        let m = AppModel()
        m.thermalSerious = true                          // the live feeds stay paused
        return m
    }

    /// Returns the seconds at which the banner opened.
    @discardableResult
    private func fly(_ m: AppModel, _ seconds: Range<Int>, from place: Coord? = nil, closing: Bool = false,
                     each: (Int) -> Void = { _ in }, _ trace: (Int) -> Reading?) -> [Int] {
        var opened: [Int] = []
        var showing = m.showsGPSIntegrityBanner
        for s in seconds.prefix(7_200) {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            if let r = trace(s) { GPSAlertTraceTests.deliver(r, at: now, to: m, from: place ?? start) }
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now); m.refreshGPSStatus() }
            if m.showsGPSIntegrityBanner, !showing { opened.append(s) }
            if closing, m.showsGPSIntegrityBanner { m.dismissGPSIntegrityBanner() }
            showing = m.showsGPSIntegrityBanner
            each(s)
        }
        return opened
    }

    private func cruise(_ s: Int) -> Reading { Reading(north: Double(s) * 60) }

    /// A coarse fix with nothing but a place in it.
    private func bare(_ s: Int, accuracy: Double = 200) -> Reading {
        Reading(north: Double(s) * 60, accuracy: accuracy, speed: -1, course: -1, verticalAccuracy: -1)
    }

    private func word(_ m: AppModel) -> String {
        GPSStatusText.word(m.gpsReadout, state: m.gpsIntegrity.state, isApproximate: false, now: m.gpsClock())
    }

    // MARK: a loss that nobody was told about

    func testALossAfterFixesWithoutASpeedIsStillALoss() {
        for (bad, accuracy) in [(2, 40.0), (3, 200.0), (1, 6.0)] {
            let m = paused()
            fly(m, 0..<240) { self.cruise($0) }
            fly(m, 240..<(240 + bad)) { self.bare($0, accuracy: accuracy) }
            let opened = fly(m, (240 + bad)..<610) { _ in nil }
            XCTAssertEqual(opened.count, 1, "\(bad) bare fixes at \(accuracy) m")
            XCTAssertTrue(m.presentPositionIsOld)
            XCTAssertEqual(word(m), "No GPS 6 min")
            XCTAssertEqual(m.profileFixMark, .old(age: "6 min"))
            XCTAssertNil(m.currentBreadcrumbFix(), "a frozen point is not a flight")
        }
    }

    func testAPoorSpellBeforeALossDoesNotHideIt() {
        let wide = paused()
        fly(wide, 0..<240) { self.cruise($0) }
        fly(wide, 240..<310) { s in var r = self.cruise(s); r.accuracy = 80; r.speedAccuracy = 4; return r }
        XCTAssertEqual(fly(wide, 310..<670) { _ in nil }.count, 1, "a minute of doubtful speeds")
        let coarse = paused()
        fly(coarse, 0..<240) { self.cruise($0) }
        XCTAssertEqual(fly(coarse, 240..<600) { self.bare($0, accuracy: 500) }, [], "coarse is not lost")
        XCTAssertEqual(fly(coarse, 600..<960) { _ in nil }.count, 1, "six minutes with no speed at all")
    }

    func testSlowAndLowAircraftAreFlyingToo() {
        let slow = paused()
        fly(slow, 0..<240) { Reading(north: Double($0) * 20.6, speed: 20.6) }
        XCTAssertEqual(fly(slow, 240..<600) { _ in nil }.count, 1, "40 kt at 4,900 ft")

        let notch = Coord(lat: 44.17, lon: -71.688)          // Franconia Notch: the grid holds the ridge
        let valley = paused()
        fly(valley, 0..<240, from: notch) { Reading(north: Double($0 % 20) * 3, speed: 60, altitude: 900) }
        XCTAssertEqual(fly(valley, 240..<600, from: notch) { _ in nil }.count, 1, "116 kt low in a valley")

        let box = paused()
        fly(box, 0..<240, each: { s in
            box.ingestStratuxGPS(StratuxGPS(coordinate: Coord(lat: self.start.lat + Double(s) * 40 / 111_320, lon: self.start.lon),
                                            fixQuality: 2, satellites: 9, altMSLft: 4_900, groundSpeedKt: 78, trackDeg: 0))
        }) { _ in nil }
        box.ingestStratuxGPS(nil)
        XCTAssertEqual(fly(box, 240..<600) { _ in nil }.count, 1, "a Stratux alone, at 78 kt")
    }

    func testAQuickLookAtAnotherAppKeepsTheLossClock() {
        let m = paused()
        fly(m, 0..<240) { self.cruise($0) }
        fly(m, 240..<360) { _ in nil }
        m.handleScenePhase(.background)
        m.handleScenePhase(.active)
        XCTAssertEqual(fly(m, 361..<900) { _ in nil }.count, 1)
        // Long away, and nobody watched: what happened meanwhile is not known.
        let away = paused()
        fly(away, 0..<240) { self.cruise($0) }
        away.handleScenePhase(.background)
        fly(away, 239..<240) { _ in nil }
        away.gpsClock = { [t0] in t0.addingTimeInterval(1_200) }
        away.handleScenePhase(.active)
        XCTAssertEqual(fly(away, 1_200..<1_600) { _ in nil }, [])
    }

    // MARK: a false position that nobody was told about

    func testAFalsePositionThatLooksParkedAlerts() {
        for course in [-1.0, 90] {
            let m = paused()
            fly(m, 0..<200) { self.cruise($0) }
            let opened = fly(m, 200..<400) { _ in
                Reading(north: 5_000, east: 25_000, accuracy: 5, speed: 0, course: course, altitude: 6)
            }
            XCTAssertEqual(opened.count, 1, "course \(course)")
            XCTAssertEqual(word(m), "GPS doubtful")
        }
    }

    func testAFalseTrackOverHigherGroundAlerts() {
        let m = paused()
        fly(m, 0..<200) { s in var r = self.cruise(s); r.altitude = 400; return r }
        // Forty miles west: ground at about a thousand feet, so the height above it reads low.
        let opened = fly(m, 200..<420) { s in var r = self.cruise(s); r.altitude = 400; r.east = -58_000; return r }
        XCTAssertEqual(opened.count, 1)
    }

    // MARK: alerts for nothing

    func testOneGlitchNeverAlertsWhateverCameBeforeIt() {
        for glitch in [45, 58, 59, 60, 61, 62, 120] {
            let m = paused()
            XCTAssertEqual(fly(m, 0..<(glitch + 120)) { s in
                var r = self.cruise(s); if s == glitch { r.east = 5_000 }; return r
            }, [], "at \(glitch) s")
        }
        let bareBefore = paused()
        XCTAssertEqual(fly(bareBefore, 0..<400) { s in
            var r = self.cruise(s)
            if s == 199 { r.course = -1; r.speed = -1 }
            if s == 200 { r.east = 5_000 }
            return r
        }, [], "the fix before it had no course")
        let poorBefore = paused()
        XCTAssertEqual(fly(poorBefore, 0..<500) { s in
            var r = self.cruise(s)
            if (200..<210).contains(s) { r.accuracy = 60 }
            if s == 270 { r.east = 5_000 }
            return r
        }, [], "a minute after a poor spell")
    }

    /// The receiver holds one place and then catches up, or runs straight on while the aircraft turns.
    func testAReceiverThatFreezesOrCoastsNeverAlerts() {
        for held in [6, 9, 12, 15, 25, 40, 90] {
            let m = paused()
            XCTAssertEqual(fly(m, 0..<600) { s in
                (200..<(200 + held)).contains(s) ? Reading(north: 200 * 60) : self.cruise(s)
            }, [], "held for \(held) s")
        }
        for coast in [5, 10, 15, 20] {
            let m = paused()
            XCTAssertEqual(fly(m, 0..<500) { s in
                if s < 200 + coast { return self.cruise(s) }
                return Reading(north: 12_000 + 600, east: Double(s - 200) * 60 - 400, course: 90)
            }, [], "ran on for \(coast) s through a turn")
        }
    }

    func testAFalsePositionDoesNotComeBackAfterClose() {
        for (out, back) in [(200, 600), (900, 1_300)] {
            let m = paused()
            let opened = fly(m, 0..<(back + 400), closing: true) { s in
                var r = self.cruise(s); if (out..<back).contains(s) { r.east = 3_700 }; return r
            }
            XCTAssertEqual(opened.count, 1, "out at \(out), back at \(back): \(opened)")
        }
        let wandering = paused()
        let opened = fly(wandering, 0..<3_100, closing: true) { s in
            var r = self.cruise(s); r.east = Double(s / 400) * 3_700; return r
        }
        XCTAssertEqual(opened.count, 1, "a new offset every 400 s: \(opened)")
    }

    func testRefusedLocationIsNotALostSignal() {
        let m = paused()
        m.deviceLocation.start()
        fly(m, 0..<240) { self.cruise($0) }
        m.deviceLocation.authorizationChanged(to: .denied)
        XCTAssertNil(m.presentPosition)
        XCTAssertEqual(fly(m, 240..<700) { _ in nil }, [])
        m.deviceLocation.stop()
    }

    func testLocationRefusedWhileTheAppIsAwayForgetsThePlace() {
        let d = DeviceLocation()
        d.locationManager(CLLocationManager(), didUpdateLocations: [
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 42.4, longitude: -71.3), altitude: 1500,
                       horizontalAccuracy: 8, verticalAccuracy: 8, course: 90, speed: 60, timestamp: Date())])
        d.pause()
        XCTAssertNotNil(d.coord)
        d.authorizationChanged(to: .denied)
        XCTAssertNil(d.coord)
        XCTAssertNil(d.lastFix)
        XCTAssertFalse(d.isRunning)
    }

    // MARK: the tools, when a fix comes with nothing but a place

    func testAStormAheadStaysAnnouncedWhenAFixHasNoTrack() async {
        let m = paused()
        m.convectiveAlertsEnabled = true
        fly(m, 0..<80) { self.cruise($0) }
        XCTAssertNotNil(m.presentPosition)
        let lat = start.lat + 79 * 60 / 111_320.0 + 34 / 60.0 + 0.2
        let now = Date()
        func ring(_ d: Double) -> [Coord] {
            [Coord(lat: lat - d, lon: -71.29 - d), Coord(lat: lat - d, lon: -71.29 + d),
             Coord(lat: lat + d, lon: -71.29 + d), Coord(lat: lat + d, lon: -71.29 - d)]
        }
        let storm = ConvectiveCell(id: "ahead", label: "Convective SIGMET 2E", polygon: ring(0.2), topsFtMSL: 45_000,
                                   baseFtMSL: nil, observedAt: now, validUntil: now.addingTimeInterval(3600),
                                   severity: nil, movingFromDeg: nil, motionKt: nil)
        m.applyConvective([storm], snapshotAt: now)
        for _ in 0..<150 where m.convectiveThreats.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(m.convectiveThreats.isEmpty, "the storm is ahead on a good fix")
        for lost in [false, true] {
            fly(m, 80..<83) { self.bare($0) }
            if lost { fly(m, 83..<130) { _ in nil } }
            m.applyConvective([storm], snapshotAt: now)
            try? await Task.sleep(nanoseconds: 700_000_000)
            XCTAssertFalse(m.convectiveThreats.isEmpty, lost ? "GPS gone" : "one bare fix")
        }
    }

    func testTheNumbersStayWhenAFixHasOnlyAPlace() async {
        let m = paused()
        fly(m, 0..<80) { self.cruise($0) }
        m.directTo("KBOS")
        for _ in 0..<150 where m.liveETAs == nil { try? await Task.sleep(nanoseconds: 20_000_000) }
        for lost in [false, true] {
            fly(m, 80..<83) { self.bare($0) }
            if lost { fly(m, 83..<110) { _ in nil } }
            XCTAssertEqual(m.gpsReadout.altitudeFtMSL ?? 0, 4_921, accuracy: 2, "lost \(lost)")
            XCTAssertEqual(m.gpsReadout.groundSpeedKt ?? 0, 116.6, accuracy: 1, "lost \(lost)")
            XCTAssertNotNil(m.gpsReadout.trackDeg, "lost \(lost)")
            XCTAssertNotNil(m.liveETAs, "lost \(lost)")
            XCTAssertNotNil(m.aglResult.reading, "lost \(lost)")
            XCTAssertEqual(m.glideSituation()?.isReachKnown, true, "lost \(lost): the altitude is seconds old")
        }
    }

    /// A position that jumps five kilometres aside for six seconds, with the recorder reading it every two.
    func testAShortGlitchIsNotFlown() {
        for poor in [true, false] {
            let m = paused()
            var logged = 0, wild = 0
            fly(m, 0..<300, each: { s in
                guard s % 2 == 0, let b = m.currentBreadcrumbFix() else { return }
                logged += 1
                if abs(b.coord.lon - self.start.lon) > 0.02 { wild += 1 }
            }) { s in
                if !poor, (180..<195).contains(s) { return nil }               // a gap in the minute before
                var r = self.cruise(s)
                if poor { r.accuracy = 40 }
                if (220..<226).contains(s) { r.east = 5_000 }
                return r
            }
            XCTAssertEqual(wild, 0, poor ? "at 40 m" : "after a gap")
            XCTAssertGreaterThan(logged, 120, "and the rest of the flight is there")
        }
    }

    func testTheProfileIsNotGreenOnceFixesAreLate() {
        let m = paused()
        fly(m, 0..<120) { self.cruise($0) }
        XCTAssertEqual(m.profileFixMark, .good)
        m.gpsClock = { [t0] in t0.addingTimeInterval(126) }
        XCTAssertNotEqual(m.profileFixMark, .good, "seven seconds is a quarter of a mile")
    }

    // MARK: many flights

    /// Half-hour flights with turns, and with everything an ordinary bad signal does, at random. The same ones every
    /// run. None of it is a loss or a false position, so there is no alert in any of them.
    func testRandomFlightsWithOrdinaryBadSignalsNeverAlert() {
        for seed in 1...8 {
            var f = RandomFlight(seed: UInt64(seed))
            let opened = fly(paused(), 0..<1_800) { _ in f.next() }
            XCTAssertEqual(opened, [], "flight \(seed)")
        }
    }

    /// Four hundred more, without the rest of the app. Then the same flights with the position moved two miles
    /// aside for good in the middle of a quiet spell: rare may not mean never.
    func testFourHundredRandomFlights() {
        var told = 0
        for seed in 1...400 {
            XCTAssertEqual(alerts(seed: seed, movedAt: nil), 0, "flight \(seed)")
            told += min(alerts(seed: seed, movedAt: 900), 1)
        }
        XCTAssertGreaterThan(told, 390, "false positions told, of 400")
    }

    private func alerts(seed: Int, movedAt: Int?) -> Int {
        var flight = RandomFlight(seed: UInt64(seed))
        let monitor = GPSIntegrityMonitor()
        var policy = GPSAlertPolicy()
        var opened = 0
        var fix: DeviceFix?
        for s in 0..<1_800 {
            let now = t0.addingTimeInterval(Double(s)), was = policy.current
            if var r = flight.next(quiet: movedAt.map { abs(s - $0) < 80 } ?? false) {
                if let movedAt, s >= movedAt { r.east += 3_900 }
                var f = DeviceFix(coord: Coord(lat: 42.4 + r.north / 111_320, lon: -71.3 + r.east / 82_200), altitudeMSLm: 1500,
                                  groundSpeedMps: r.speed < 0 ? nil : r.speed, courseDeg: r.course < 0 ? nil : r.course,
                                  horizontalAccuracyM: r.accuracy)
                f.timestamp = now
                f.speedAccuracyMps = r.speedAccuracy
                monitor.ingest(f)
                fix = f
            }
            if s % 5 == 0 { monitor.tick(now: now) }
            let a = monitor.assessment
            let live = a.isFixStale ? nil : fix.map {
                GPSAlertPolicy.Live(at: $0.timestamp, speedKt: $0.groundSpeedKt, aboveGroundFt: 4_500, isOwnReceiver: true) }
            policy.update(live: live, goodSky: true, displaced: a.displacedM != nil, unproven: a.isJumpUnproven, now: now)
            if policy.current != nil, was == nil { opened += 1 }
        }
        return opened
    }
}

/// A flight that turns now and then, seen through a receiver that has a bad spell every minute or two.
struct RandomFlight {
    private enum Spell: CaseIterable { case none, wingDip, glitch, shortGlitch, held, coast, bare, coarse, gap, correction, badSpeed }
    private var x: UInt64
    private var north = 0.0, east = 0.0, course = 0.0, turn = 0.0
    private var shown = GPSAlertTraceTests.Reading()
    private var spell = Spell.none
    private var left = 90
    private var offset = (north: 0.0, east: 0.0)

    init(seed: UInt64) { x = seed &* 7_919 }

    private mutating func random(_ range: ClosedRange<Double>) -> Double {
        x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return range.lowerBound + Double(x >> 33) / Double(UInt32.max >> 1) * (range.upperBound - range.lowerBound)
    }

    private mutating func newSpell() {
        if spell != .none { spell = .none; left = Int(random(5...150)); return }
        spell = Spell.allCases[min(Int(random(0...11)), 10)]
        let longest: Double
        switch spell {
        case .none, .bare: longest = 60
        case .glitch: longest = 1
        case .shortGlitch: longest = 15
        case .held: longest = 45
        case .coast: longest = 20
        case .wingDip, .badSpeed: longest = 60
        case .coarse, .correction, .gap: longest = 110
        }
        left = Int(random(1...longest))
        let far = random(600...9_000), way = random(0...(2 * .pi))
        offset = (far * cos(way), far * sin(way))
    }

    /// `quiet`: no bad spell begins, and one that is on ends.
    mutating func next(quiet: Bool = false) -> GPSAlertTraceTests.Reading? {
        if random(0...1) < 0.01 { turn = turn == 0 ? (random(0...1) < 0.5 ? 3 : -3) : 0 }
        course = (course + turn + 360).truncatingRemainder(dividingBy: 360)
        north += 60 * cos(course * .pi / 180)
        east += 60 * sin(course * .pi / 180)
        left -= 1
        if quiet { spell = .none; left = 20 } else if left < 0 { newSpell() }
        var r = GPSAlertTraceTests.Reading(north: north + random(-4...4), east: east + random(-4...4),
                                           accuracy: random(4...12), course: course)
        switch spell {
        case .none: break
        case .gap: return nil
        case .wingDip:
            if random(0...1) < 0.4 { return nil }
            r.accuracy = random(25...180); r.north += random(-60...60); r.speedAccuracy = 4
        case .glitch, .shortGlitch: r.north += offset.north; r.east += offset.east
        case .held: r.north = shown.north; r.east = shown.east; r.course = shown.course
        case .coast:
            r.north = shown.north + 60 * cos(shown.course * .pi / 180)
            r.east = shown.east + 60 * sin(shown.course * .pi / 180)
            r.course = shown.course
        case .bare: r.speed = -1; r.course = -1
        case .coarse: r.accuracy = random(20...500); r.north += random(-0.5...0.5) * r.accuracy
        case .correction: r.accuracy = 400; r.north += offset.north / 3; r.east += offset.east / 3
        case .badSpeed: r.speed += random(-15...15)
        }
        shown = r
        return r
    }
}
