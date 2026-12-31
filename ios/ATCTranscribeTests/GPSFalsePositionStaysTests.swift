import XCTest
@testable import ATCTranscribe

/// A position that stepped away and never came back is not good again because time has passed. And Silence, which
/// is for one flight, ends with that flight.
@MainActor
final class GPSFalsePositionStaysTests: XCTestCase {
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

    private func fly(_ m: AppModel, _ seconds: Range<Int>, east: Double = 0, gps: Bool = true, parked: Bool = false) {
        for s in seconds.prefix(7_200) {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            if gps {
                let r = parked ? GPSAlertTraceTests.Reading(north: 30_000, speed: 0, course: -1, altitude: 45)
                               : GPSAlertTraceTests.Reading(north: Double(s) * 60, east: east)
                GPSAlertTraceTests.deliver(r, at: now, to: m, from: start)
            }
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
        }
    }
    private func word(_ m: AppModel) -> String {
        GPSStatusText.word(m.gpsReadout, state: m.gpsIntegrity.state, isApproximate: m.gpsIntegrity.isApproximate,
                           isDisplaced: m.isGPSDisplaced, now: m.gpsClock())
    }

    /// It moved two miles at 200 s. An hour later it is still two miles off, and nothing may say "good".
    func testAPositionThatNeverComesBackIsNeverGoodAgain() {
        let m = AppModel()
        fly(m, 0..<200)
        fly(m, 200..<900, east: 3_700)
        XCTAssertEqual(m.gpsBanner, .alert(.falsePosition), "the warning does not close by itself")
        XCTAssertEqual(word(m), "GPS doubtful")
        XCTAssertEqual(m.profileFixMark, .poor)
        XCTAssertNotNil(m.presentPosition, "and it is still used")
        m.dismissGPSIntegrityBanner()
        fly(m, 900..<3_800, east: 3_700)
        XCTAssertNil(m.gpsBanner, "closed is closed")
        XCTAssertEqual(word(m), "GPS doubtful")
        fly(m, 3_800..<3_830)
        XCTAssertEqual(word(m), "Good", "it came back")
        XCTAssertNil(m.gpsBanner)
        XCTAssertEqual(m.profileFixMark, .good)
    }

    /// A false position often ends in a lost signal, so the step back itself is not seen.
    func testComingBackAcrossAGapIsComingBack() {
        for gap in [8, 20, 60, 110] {
            let m = AppModel()
            fly(m, 0..<200)
            fly(m, 200..<600, east: 3_700)
            fly(m, 600..<(600 + gap), gps: false)
            fly(m, (600 + gap)..<(640 + gap))
            XCTAssertEqual(word(m), "Good", "\(gap) s")
            XCTAssertNil(m.gpsBanner, "\(gap) s")
        }
    }
    func testAGapAloneSettlesNothing() {
        for (gap, east) in [(8, 3_700.0), (60, 3_700), (110, 3_700), (60, 2_000), (110, 2_000)] {
            let m = AppModel()
            fly(m, 0..<200)
            fly(m, 200..<600, east: east)
            fly(m, 600..<(600 + gap), gps: false)
            fly(m, (600 + gap)..<(640 + gap), east: east)
            XCTAssertEqual(word(m), "GPS doubtful", "\(gap) s, \(east) m")
        }
    }

    // MARK: every way back, and no other

    private func read(_ m: AppModel, _ seconds: Range<Int>, _ at: (Int) -> GPSAlertTraceTests.Reading?) {
        for s in seconds.prefix(9_000) {
            let now = t0.addingTimeInterval(Double(s))
            m.gpsClock = { now }
            if let r = at(s) { GPSAlertTraceTests.deliver(r, at: now, to: m, from: start) }
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
        }
    }
    private func cruise(_ s: Int) -> GPSAlertTraceTests.Reading { .init(north: Double(s) * 60) }
    /// The best known kind: an airport 20 miles away, standing still.
    private let airport = GPSAlertTraceTests.Reading(north: 12_000, east: 37_000, speed: 0, course: -1, altitude: 45)

    func testAReceiverThatIsRightAgainIsGoodAgain() {
        let coarse = AppModel()                                 // the first true fix is a coarse one
        fly(coarse, 0..<200); fly(coarse, 200..<600, east: 3_700)
        read(coarse, 600..<601) { s in var r = self.cruise(s); r.accuracy = 60; return r }
        fly(coarse, 601..<640)
        XCTAssertEqual(word(coarse), "Good")

        for away in [60, 600, 1_800] {                          // back from a fixed place, miles further on
            let m = AppModel()
            fly(m, 0..<200)
            read(m, 200..<(200 + away)) { _ in self.airport }
            XCTAssertEqual(word(m), "GPS doubtful")
            fly(m, (200 + away)..<(200 + away + 170))
            if away > 60 { XCTAssertEqual(word(m), "GPS doubtful", "possible, not yet proven") }
            XCTAssertNotNil(m.presentPosition)
            fly(m, (200 + away + 170)..<(200 + away + 220))
            XCTAssertEqual(word(m), "Good", "\(away)")
            XCTAssertNil(m.gpsBanner)
        }

        let long = AppModel()                                   // the signal was gone for minutes in between
        fly(long, 0..<200); fly(long, 200..<600, east: 3_700)
        fly(long, 600..<800, gps: false); fly(long, 800..<1_120)
        XCTAssertEqual(word(long), "Good")

        let glance = AppModel()                                 // the pilot looked at another app meanwhile
        fly(glance, 0..<200); fly(glance, 200..<600, east: 3_700)
        glance.handleScenePhase(.background)
        glance.gpsClock = { self.t0.addingTimeInterval(612) }
        glance.handleScenePhase(.active)
        fly(glance, 612..<650)
        XCTAssertEqual(word(glance), "Good")
    }

    /// It comes and goes. At no second may the false place be called good.
    func testAFalsePositionThatComesAndGoesIsNeverGood() {
        for isAirport in [true, false] {
            for (falseS, trueS) in [(400, 60), (400, 40), (120, 25), (400, 230)] {
                let m = AppModel()
                fly(m, 0..<200)
                var s = 200
                for _ in 0..<4 {
                    for k in s..<(s + falseS) {
                        read(m, k..<(k + 1)) { t in
                            if isAirport { return self.airport }
                            var r = self.cruise(t); r.east = 3_700; return r
                        }
                        XCTAssertNotEqual(word(m), "Good", "\(isAirport) \(falseS) \(trueS), \(k) s")
                        XCTAssertNotEqual(m.profileFixMark, .good, "\(k) s")
                    }
                    s += falseS
                    fly(m, s..<(s + trueS)); s += trueS
                }
            }
        }
    }

    /// Further away again is not back, and nor is a second false airport.
    func testAnotherStepAwayIsNotTheWayBack() {
        let m = AppModel()
        fly(m, 0..<200); fly(m, 200..<600, east: 3_700); fly(m, 600..<1_500, east: 7_400)
        XCTAssertEqual(word(m), "GPS doubtful")
        let n = AppModel()
        fly(n, 0..<200)
        read(n, 200..<600) { _ in self.airport }
        read(n, 600..<1_500) { _ in var r = self.airport; r.east = -160_000; return r }
        XCTAssertEqual(word(n), "GPS doubtful")
    }

    /// Two hours in the air with GPS that says it is parked at an airport. That is not a landing.
    func testAFalseAirportIsNotALanding() {
        let m = AppModel()
        fly(m, 0..<200)
        m.silenceGPSAlerts()
        read(m, 200..<7_400) { _ in self.airport }
        XCTAssertEqual(word(m), "GPS doubtful")
        XCTAssertNotEqual(m.profileFixMark, .good)
        XCTAssertFalse(m.gpsAlertsOn, "the pilot's Silence is for the whole flight")
    }

    /// The warning stays the warning, for as long as it is left open.
    func testTheOpenWarningIsNotReplaced() {
        let m = AppModel()
        fly(m, 0..<200); fly(m, 200..<1_400, east: 3_700)
        XCTAssertEqual(m.gpsBanner, .alert(.falsePosition))
        fly(m, 1_400..<1_600, gps: false)
        XCTAssertEqual(m.gpsBanner, .alert(.falsePosition))
        fly(m, 1_600..<1_640, east: 3_700)
        XCTAssertEqual(m.gpsBanner, .alert(.falsePosition))
    }

    /// A pilot who has checked it has the last word.
    func testThePilotCanSayItIsRight() {
        let m = AppModel()
        fly(m, 0..<200); fly(m, 200..<900, east: 3_700)
        m.confirmGPSPosition()
        XCTAssertNil(m.gpsBanner)
        fly(m, 900..<1_500, east: 3_700)
        XCTAssertEqual(word(m), "Good")
        XCTAssertNil(m.gpsBanner)
    }

    // MARK: Silence is for one flight

    /// Silence on the ramp is for the next flight, and leaves the end of the last one alone.
    func testSilenceAfterLandingDoesNotKeepTheDoubt() {
        let m = AppModel()
        fly(m, 0..<200); fly(m, 200..<700, east: 3_700)
        let p = GPSAlertTraceTests.Reading(north: 42_000, east: 3_700, speed: 0, course: -1, altitude: 45)
        read(m, 700..<760) { s in var r = p; r.speed = Double(760 - s); r.course = 0; r.north = 42_000 - Double((760 - s) * (760 - s)) / 2; return r }
        read(m, 760..<800) { _ in p }
        m.silenceGPSAlerts()
        read(m, 800..<2_700) { _ in p }
        XCTAssertEqual(word(m), "Good", "a flight that is over")
        XCTAssertFalse(m.gpsAlertsOn, "silenced for the next one")
    }

    func testSilenceEndsAfterTheLanding() {
        let m = AppModel()
        fly(m, 0..<120)
        m.silenceGPSAlerts()
        fly(m, 120..<500)
        fly(m, 500..<700, parked: true)
        XCTAssertFalse(m.gpsAlertsOn, "a stop on the runway is not the end of it")
        fly(m, 700..<1_120, parked: true)
        XCTAssertTrue(m.gpsAlertsOn)
        XCTAssertNil(m.gpsBanner)
        m.silenceGPSAlerts()                                    // for the next one, said on the ramp
        fly(m, 1_120..<2_400, parked: true)
        XCTAssertFalse(m.gpsAlertsOn)
    }

    // MARK: the plate

    /// The figure a false position gives for itself is not repeated.
    func testThePlateDoesNotRepeatAFalseClaim() {
        func mark(_ s: GPSIntegrityState, _ m: Double, displaced: Double? = nil) -> PlateOwnshipMark {
            var a = GPSIntegrityAssessment(state: s, reasons: [], at: t0, horizontalAccuracyM: m)
            a.displacedM = displaced
            return .of(a)
        }
        XCTAssertEqual(mark(.suspect, 5), .doubtful(isRed: true))
        XCTAssertEqual(mark(.degraded, 5, displaced: 3_700), .doubtful(isRed: false))
        XCTAssertEqual(mark(.degraded, 5), .doubtful(isRed: false), "one odd reading")
        XCTAssertEqual(mark(.degraded, 60), .poor(radiusM: 60, isRed: false))
        XCTAssertEqual(mark(.unreliable, 400), .poor(radiusM: 400, isRed: true))
    }
}
