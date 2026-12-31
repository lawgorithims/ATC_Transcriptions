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
        fly(m, 3_800..<4_090)
        XCTAssertEqual(word(m), "GPS doubtful", "it leapt somewhere else, and has to hold there")
        fly(m, 4_090..<4_110)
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
            fly(m, (600 + gap)..<(910 + gap))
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
            fly(m, (600 + gap)..<(1_000 + gap), east: east)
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
        fly(coarse, 601..<910)
        XCTAssertEqual(word(coarse), "Good")

        for away in [60, 600, 1_800] {                          // back from a fixed place, miles further on
            let m = AppModel()
            fly(m, 0..<200)
            read(m, 200..<(200 + away)) { _ in self.airport }
            XCTAssertEqual(word(m), "GPS doubtful")
            fly(m, (200 + away)..<(200 + away + 280))
            XCTAssertEqual(word(m), "GPS doubtful", "possible, not yet proven")
            XCTAssertNotNil(m.presentPosition)
            fly(m, (200 + away + 280)..<(200 + away + 310))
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
        fly(glance, 612..<920)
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
        n.silenceGPSAlerts()
        fly(n, 0..<200)
        read(n, 200..<600) { _ in self.airport }
        read(n, 600..<1_500) { _ in var r = self.airport; r.east = -160_000; return r }
        XCTAssertEqual(word(n), "GPS doubtful")
        XCTAssertFalse(n.gpsAlertsOn, "nor is it a landing")
    }

    /// The way back starts again at every leap, but a receiver that freezes for a moment has not leapt.
    func testSmallHiccupsDoNotKeepTheDoubt() {
        let m = AppModel()
        fly(m, 0..<200)
        read(m, 200..<800) { _ in self.airport }
        read(m, 800..<1_130) { s in self.cruise(s % 90 < 8 ? s - s % 90 : s) }
        XCTAssertEqual(word(m), "Good")
    }

    /// Jamming and then a false position: the signal is lost, or coarse, just before the step.
    func testAFalsePositionAfterALostSignalIsTold() {
        for gap in [6, 40, 100] {
            let m = AppModel()
            fly(m, 0..<200)
            read(m, (200 + gap)..<(400 + gap)) { _ in self.airport }
            XCTAssertEqual(m.gpsBanner, .alert(.falsePosition), "\(gap) s")
            fly(m, (400 + gap)..<(710 + gap))
            XCTAssertEqual(word(m), "Good", "\(gap) s")
        }
        let coarse = AppModel()
        fly(coarse, 0..<200)
        read(coarse, 200..<201) { s in var r = self.cruise(s); r.accuracy = 60; return r }
        read(coarse, 201..<400) { _ in self.airport }
        XCTAssertEqual(coarse.gpsBanner, .alert(.falsePosition))
    }

    private func lookAway(_ m: AppModel, from: Int, to: Int) {
        m.gpsClock = { self.t0.addingTimeInterval(Double(from)) }
        m.handleScenePhase(.background)
        m.gpsClock = { self.t0.addingTimeInterval(Double(to)) }
        m.handleScenePhase(.active)
    }

    /// A jet's cruise between two slow ends, asleep or without a signal, is no step. Nobody saw how fast it flew.
    func testAFastLegNobodySawIsNotAFalsePosition() {
        for asleep in [true, false] {
            for seconds in [900, 5_400] {
                let m = AppModel(), end = 200 + seconds, far = Double(seconds) * 220
                read(m, 0..<200) { s in .init(north: Double(s) * 80, speed: 80) }
                if asleep { lookAway(m, from: 200, to: end) } else { read(m, 200..<end) { _ in nil } }
                read(m, end..<(end + 200)) { s in .init(north: far + Double(s - end) * 75, speed: 75) }
                XCTAssertEqual(word(m), "Good", "asleep \(asleep), \(seconds) s")
                XCTAssertFalse(m.isGPSDisplaced)
                XCTAssertNil(m.gpsBanner)
            }
        }
    }

    /// Two minutes in another app do not take back the warning.
    func testTheWarningIsStillThereAfterALookElsewhere() {
        let m = AppModel()
        fly(m, 0..<200)
        fly(m, 200..<300, east: 3_700)
        XCTAssertEqual(m.gpsBanner, .alert(.falsePosition))
        lookAway(m, from: 300, to: 430)
        fly(m, 430..<500, east: 3_700)
        XCTAssertEqual(m.gpsBanner, .alert(.falsePosition))
        fly(m, 500..<830)
        XCTAssertNil(m.gpsBanner)
        XCTAssertEqual(word(m), "Good")
    }

    /// The signal flickers, is right for half a minute, and then leaps.
    func testAFalsePositionSoonAfterAFlickerIsTold() {
        let m = AppModel()
        fly(m, 0..<200)
        fly(m, 206..<236)
        read(m, 236..<300) { _ in self.airport }
        XCTAssertEqual(m.gpsBanner, .alert(.falsePosition))
    }

    /// The false track freezes for a moment and goes on. It has not come back.
    func testAFreezeOnTheFalseTrackIsNotAReturn() {
        let m = AppModel()
        fly(m, 0..<200)
        read(m, 200..<1_100) { s in .init(north: Double((400..<410).contains(s) ? 400 : s) * 60, east: 20_000) }
        XCTAssertEqual(word(m), "GPS doubtful")
    }

    /// Ahead of the aircraft, it is easily taken for the aircraft itself, a little later.
    func testAFalsePositionAheadIsFollowed() {
        for flicker in [1, 15] {
            let m = AppModel()
            fly(m, 0..<200)
            read(m, 200..<1_400) { s in
                (400..<(400 + flicker)).contains(s) ? self.cruise(s) : .init(north: Double(s) * 60 + 2_000)
            }
            XCTAssertEqual(word(m), "GPS doubtful", "seen true for \(flicker) s")
        }
        let m = AppModel()                                      // and it drifts, so the way back is not the way there
        fly(m, 0..<200)
        read(m, 200..<500) { s in .init(north: Double(s) * 60 + 2_000 + Double(s - 200) * 2.3) }
        XCTAssertEqual(word(m), "GPS doubtful")
        fly(m, 500..<810)
        XCTAssertEqual(word(m), "Good")
    }

    /// Believed again, the same false airport is known at once, also after a look at another app.
    func testAFalseAirportIsRemembered() {
        let m = AppModel()
        fly(m, 0..<200)
        read(m, 200..<260) { _ in self.airport }
        fly(m, 260..<700)
        XCTAssertEqual(word(m), "Good")
        read(m, 700..<702) { _ in self.airport }
        XCTAssertEqual(word(m), "GPS doubtful")
        read(m, 702..<709) { _ in nil }
        read(m, 709..<1_700) { _ in self.airport }
        XCTAssertEqual(word(m), "GPS doubtful")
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

    /// A doubted position cannot say the flight is over. The pilot can.
    func testADoubtedPositionDoesNotEndTheFlight() {
        let m = AppModel()
        fly(m, 0..<200); fly(m, 200..<700, east: 3_700)
        m.silenceGPSAlerts()
        let p = GPSAlertTraceTests.Reading(north: 42_000, east: 3_700, speed: 0, course: -1, altitude: 45)
        read(m, 700..<760) { s in var r = p; r.speed = Double(760 - s); r.course = 0; r.north = 42_000 + 1_800 - Double((760 - s) * (760 - s)) / 2; return r }
        read(m, 760..<3_000) { _ in var r = p; r.north = 43_800; return r }
        XCTAssertEqual(word(m), "GPS doubtful")
        XCTAssertFalse(m.gpsAlertsOn)
        m.confirmGPSPosition()
        read(m, 3_000..<3_700) { _ in var r = p; r.north = 43_800; return r }
        XCTAssertEqual(word(m), "Good")
        XCTAssertTrue(m.gpsAlertsOn, "it has landed")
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
