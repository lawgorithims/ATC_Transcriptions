import XCTest
@testable import ATCTranscribe

/// Jamming seldom cuts the signal at once. The fixes on the way down are coarse and cannot measure the speed, and
/// must not be taken as proof that the aircraft was not flying. The alert waits just as long as for a clean loss.
@MainActor
final class JammingOnsetTests: XCTestCase {
    private typealias Reading = GPSAlertTraceTests.Reading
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

    /// Two minutes of cruise, then `fade`, then only positions from a phone mast. `seconds` counts from the loss.
    private func open(fade: [Reading], lostFor seconds: Int, skip: Int = 0) -> (banner: Bool, threat: GPSThreat) {
        let m = AppModel(), t0 = Date(), lost = 120 + fade.count
        for s in 0..<(lost + seconds) {
            if s == 120, skip > 0 {                 // put away in flight, and opened again `skip` seconds later
                m.handleScenePhase(.background)
                m.gpsClock = { t0.addingTimeInterval(Double(s + skip)) }
                m.handleScenePhase(.active)
            }
            var r = Reading(accuracy: 1_414, speed: -1, course: -1)
            if s < 120 { r = Reading() } else if s < lost { r = fade[s - 120] }
            r.north = Double(s) * 60
            let now = t0.addingTimeInterval(Double(s < 120 ? s : s + skip))
            m.gpsClock = { now }
            GPSAlertTraceTests.deliver(r, at: now, to: m, from: Coord(lat: 42.47, lon: -71.29))
            if s % 5 == 0 { m.deviceLocation.checkStaleness(now: now) }
        }
        defer { m.handleScenePhase(.background) }
        return (m.showsGPSIntegrityBanner, m.gpsThreat.threat)
    }

    func testASignalThatFadesStillAlerts() {
        let fades: [[Reading]] = [
            [Reading(accuracy: 50, speedAccuracy: 3)],
            [Reading(accuracy: 65, speed: -1)],
            [Reading(accuracy: 50, speedAccuracy: 40)],
            (1...60).map { Reading(accuracy: 35 + Double($0), speedAccuracy: 4) },
        ]
        for (n, fade) in fades.enumerated() {
            XCTAssertFalse(open(fade: fade, lostFor: 120).banner, "fade \(n): two minutes is not yet an alert")
            XCTAssertTrue(open(fade: fade, lostFor: 200).banner, "fade \(n)")
            XCTAssertEqual(open(fade: fade, lostFor: 340).threat, .jamming, "fade \(n)")
        }
    }

    /// A slow speed is a slow speed, however roughly it was measured.
    func testARoughTaxiSpeedStillSaysNotFlying() {
        let taxi = (1...40).map { _ in Reading(accuracy: 40, speed: 6, speedAccuracy: 4, altitude: 45) }
        XCTAssertFalse(open(fade: taxi, lostFor: 340).banner)
    }

    /// The app was away while the aircraft landed, and wakes up indoors on Wi-Fi positions.
    func testAFixWithNoSpeedAfterAGapIsNotEvidenceOfFlight() {
        XCTAssertFalse(open(fade: [Reading(accuracy: 65, speed: -1)], lostFor: 340, skip: 2_400).banner)
    }
}
