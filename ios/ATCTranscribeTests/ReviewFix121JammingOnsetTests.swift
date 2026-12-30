import XCTest
@testable import ATCTranscribe

/// Jamming seldom cuts the signal at once. The fixes on the way down cannot measure the speed, and must not be
/// taken as proof that the aircraft was not flying.
final class JammingOnsetTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let sky = PredictedDOP(gdop: 2.1, pdop: 1.8, hdop: 1.0, vdop: 1.5, tdop: 1.0)

    private func fix(_ s: Double, accuracy: Double, speed: Double?, speedError: Double? = nil) -> DeviceFix {
        var f = DeviceFix(coord: Coord(lat: 33 + 60 * s / 111_320, lon: -97), altitudeMSLm: nil,
                          groundSpeedMps: speed, courseDeg: 0, horizontalAccuracyM: accuracy)
        f.speedAccuracyMps = speedError
        f.timestamp = t0.addingTimeInterval(s)
        return f
    }
    private func cruising() -> GPSIntegrityMonitor {
        let m = GPSIntegrityMonitor()
        for s in -10...0 { m.ingest(fix(Double(s), accuracy: 5, speed: 60, speedError: 0.5)) }
        return m
    }
    /// What it is called once every fix from `from` to `to` has been coarse.
    private func verdict(_ m: GPSIntegrityMonitor, lost from: Int, to: Int) -> GPSThreat {
        for s in from...to { m.ingest(fix(Double(s), accuracy: 1_414, speed: nil)) }
        return GPSThreatClassifier.classify(integrity: m.assessment, predictedDOP: sky, satellitesAboveMask: 11,
                                            otherReceiverHasFix: false, now: m.assessment.at).threat
    }

    func testASignalThatFadesIsStillJamming() {
        for (accuracy, speed, error) in [(50.0, 60.0, 3.0), (65, nil, nil), (50, 60, 40)] as [(Double, Double?, Double?)] {
            let m = cruising()
            m.ingest(fix(1, accuracy: accuracy, speed: speed, speedError: error))
            XCTAssertEqual(verdict(m, lost: 2, to: 120), .jamming, "\(accuracy) m, \(String(describing: error))")
        }
    }

    func testAFadeOfAMinuteIsStillJamming() {
        let m = cruising()
        for s in 1...60 { m.ingest(fix(Double(s), accuracy: 35 + Double(s), speed: 60, speedError: 4)) }
        XCTAssertEqual(verdict(m, lost: 61, to: 70), .jamming)
    }

    /// A slow speed is a slow speed, however roughly it was measured.
    func testARoughTaxiSpeedStillSaysNotFlying() {
        let m = cruising()
        m.ingest(fix(1, accuracy: 40, speed: 6, speedError: 4))
        XCTAssertEqual(verdict(m, lost: 2, to: 120), .degraded)
    }

    /// The app was away while the aircraft landed, and wakes up indoors on Wi-Fi positions.
    func testAFixWithNoSpeedAfterAGapIsNotEvidenceOfFlight() {
        let m = cruising()
        m.ingest(fix(600, accuracy: 65, speed: nil))
        XCTAssertEqual(verdict(m, lost: 601, to: 700), .degraded)
    }
}
