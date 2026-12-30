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

    // MARK: Silence is for one flight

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
