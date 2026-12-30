import XCTest
import CoreLocation
@testable import ATCTranscribe

/// A fresh almanac turns the jamming warning back on, so everything that looks like jamming and is not has to
/// stay quiet: Precise Location off, one bad fix, an iPad indoors, a taxi into a hangar, a dead GPS puck.
/// These run the real monitor into the real classifier under a perfect predicted sky, the case where only the
/// evidence from the receiver can hold the word back.
final class GPSJammingFalseAlarmTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let sky = PredictedDOP(gdop: 2.1, pdop: 1.8, hdop: 1.0, vdop: 1.5, tdop: 1.0)

    private func fix(_ s: Double, accuracy: Double, speed: Double?) -> DeviceFix {
        // North at the stated speed, so honest motion never reads as a jump.
        var f = DeviceFix(coord: Coord(lat: 33 + (speed ?? 0) * s / 111_320, lon: -97), altitudeMSLm: nil,
                          groundSpeedMps: speed, courseDeg: 0, horizontalAccuracyM: accuracy)
        f.timestamp = t0.addingTimeInterval(s)
        return f
    }

    private func threat(_ a: GPSIntegrityAssessment, stratux: Bool = false) -> GPSThreatAssessment {
        GPSThreatClassifier.classify(integrity: a, predictedDOP: sky, satellitesAboveMask: 11,
                                     otherReceiverHasFix: stratux, now: a.at)
    }

    /// Ten seconds at `speed` with a good fix, the last at t = 0.
    private func monitor(speed: Double?, accessory: Bool = false) -> GPSIntegrityMonitor {
        let m = GPSIntegrityMonitor()
        for s in -10...0 {
            var f = fix(Double(s), accuracy: 5, speed: speed)
            f.isFromAccessory = accessory
            m.ingest(f)
        }
        return m
    }

    /// `seconds` of coarse fixes, one a second.
    @discardableResult
    private func coarse(_ m: GPSIntegrityMonitor, _ range: ClosedRange<Int>,
                        accuracy: Double = 1_414) -> GPSIntegrityAssessment {
        for s in range { m.ingest(fix(Double(s), accuracy: accuracy, speed: nil)) }
        return m.assessment
    }

    // MARK: it still speaks

    func testAccuracyLostInCruiseIsJamming() {
        let m = monitor(speed: 60)
        XCTAssertEqual(threat(coarse(m, 1...31)).threat, .jamming)
    }

    func testFixesLostInCruiseIsJamming() {
        let m = monitor(speed: 60)
        XCTAssertNotEqual(threat(m.tick(now: t0.addingTimeInterval(12))).threat, .jamming, "late, not lost")
        XCTAssertEqual(threat(m.tick(now: t0.addingTimeInterval(31))).threat, .jamming)
    }

    // MARK: Precise Location off

    /// The device was flying with a good fix, so only the setting can explain the loss.
    func testPreciseLocationOffIsNamedAndNeverJamming() {
        let m = monitor(speed: 60)
        for s in 1...60 {
            var f = fix(Double(s), accuracy: 5_000, speed: nil)
            f.isApproximate = true
            let a = threat(m.ingest(f))
            XCTAssertEqual(a.threat, .degraded, "at \(s) s")
            XCTAssertEqual(a.reasons, [.preciseLocationOff])
            XCTAssertTrue(a.advisory.contains("Location Services"), "it says where the switch is")
        }
        let quiet = m.tick(now: t0.addingTimeInterval(200))
        XCTAssertEqual(threat(quiet).threat, .degraded)
    }

    /// Blurred by miles is not one noisy reading: it is unusable from the first fix, on a plate above all.
    func testAnApproximateFixIsUnusableAtOnce() {
        let m = GPSIntegrityMonitor()
        var f = fix(0, accuracy: 5_000, speed: nil)
        f.isApproximate = true
        XCTAssertEqual(m.ingest(f).state, .unreliable)
        XCTAssertFalse(m.assessment.isTrustedForGuidance)
    }

    func testTheBannerNamesTheSetting() {
        var a = GPSIntegrityAssessment(state: .unreliable, reasons: [.accuracyUnusable], at: t0, horizontalAccuracyM: 5_000)
        a.isApproximate = true
        let b = GPSIntegrityBanner(assessment: a, palette: AppTheme.cockpit.palette, threat: threat(a))
        XCTAssertEqual(b.headline, "Precise Location is off")
        XCTAssertTrue(b.detail.contains("Settings"))
    }

    /// Turning the setting off or on moves the point by miles in a moment. That is not the airplane moving.
    func testChangingTheSettingIsNotSpoofing() {
        let d = DeviceLocation()
        func deliver(_ lat: Double, accuracy: Double, ago: Double) {
            d.locationManager(CLLocationManager(), didUpdateLocations: [
                CLLocation(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: -71), altitude: 900,
                           horizontalAccuracy: accuracy, verticalAccuracy: 8, course: 90, speed: 60,
                           timestamp: Date().addingTimeInterval(-ago))])
        }
        deliver(42, accuracy: 5, ago: 3)
        d.precisionChanged(to: .reducedAccuracy)
        XCTAssertNil(d.coord, "the exact position is not carried into the blurred feed")
        deliver(42.08, accuracy: 4_000, ago: 2)
        XCTAssertTrue(d.integrity.isApproximate)
        XCTAssertNotEqual(d.integrity.state, .suspect)
        d.precisionChanged(to: .fullAccuracy)
        deliver(42, accuracy: 5, ago: 1)
        XCTAssertEqual(d.integrity.state, .nominal)
        XCTAssertFalse(d.integrity.isApproximate)
    }

    // MARK: one bad fix

    func testOneBadFixIsNotJamming() {
        let m = monitor(speed: 60)
        XCTAssertNotEqual(threat(m.ingest(fix(1, accuracy: 900, speed: 60))).threat, .jamming)
        for t in [3.0, 8, 13, 18, 23, 28] {            // the 5 s tick reads the same bad fix again
            XCTAssertNotEqual(threat(m.tick(now: t0.addingTimeInterval(t))).threat, .jamming, "one fix, read at \(t) s")
        }
        XCTAssertEqual(threat(m.ingest(fix(29, accuracy: 5, speed: 60))).threat, .none)
    }

    /// The iPad turned over, or shaded by the wing, for less time than a loss takes.
    func testAShortDipIsNotJamming() {
        let m = monitor(speed: 60)
        XCTAssertNotEqual(threat(coarse(m, 1...20)).threat, .jamming)
        XCTAssertEqual(threat(m.ingest(fix(21, accuracy: 6, speed: 60))).threat, .none)
    }

    // MARK: indoors

    func testAnIPadIndoorsIsNeverJammed() {
        let m = GPSIntegrityMonitor()
        for s in 0...600 {
            let a = threat(m.ingest(fix(Double(s), accuracy: s % 3 == 0 ? 165 : 1_414, speed: nil)))
            XCTAssertEqual(a.threat, .degraded, "at \(s) s")
            XCTAssertEqual(a.reasons, [.causeUnknown], "and it does not blame a sky that is fine")
        }
    }

    /// Landed, taxied in, parked under a roof. The last good fix was at taxi speed.
    func testTaxiingIntoAHangarIsNotJamming() {
        let m = monitor(speed: 60)
        for s in 1...60 { m.ingest(fix(Double(s), accuracy: 8, speed: 6)) }
        XCTAssertNotEqual(threat(coarse(m, 61...400)).threat, .jamming)
    }

    /// The same, with the fixes stopping instead of going coarse while still rolling.
    func testFixesStoppingAtTaxiSpeedIsNotJamming() {
        let m = monitor(speed: 6)
        XCTAssertNotEqual(threat(m.tick(now: t0.addingTimeInterval(60))).threat, .jamming)
    }

    /// Half an hour on, the aircraft may be down and indoors; the last good fix says nothing about now.
    func testAnOldFlightIsNotEvidence() {
        let m = monitor(speed: 60)
        XCTAssertNotEqual(threat(coarse(m, 1_801...1_860)).threat, .jamming)
    }

    // MARK: other receivers

    func testADeadExternalReceiverIsNotJamming() {
        let m = monitor(speed: 60, accessory: true)
        XCTAssertNotEqual(threat(coarse(m, 1...90)).threat, .jamming)
    }

    func testAWorkingStratuxBesideItIsNotJamming() {
        let m = monitor(speed: 60)
        let a = coarse(m, 1...40)
        XCTAssertEqual(threat(a, stratux: false).threat, .jamming)
        XCTAssertEqual(threat(a, stratux: true).threat, .degraded, "a jammer takes both")
    }

    // MARK: spoofing

    /// A cell-tower fix good to a mile, then the satellites come back a mile away, one second later.
    func testAFirstGoodFixAfterACoarseOneIsNotSpoofing() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(0, accuracy: 1_600, speed: nil))
        var f = fix(1, accuracy: 5, speed: nil)
        f.coord = Coord(lat: 33 + 1_500 / 111_320, lon: -97)
        XCTAssertEqual(m.ingest(f).state, .nominal)
    }

    func testATeleportBetweenGoodFixesIsStillSpoofing() {
        let m = monitor(speed: 60)
        var f = fix(1, accuracy: 5, speed: 60)
        f.coord = Coord(lat: 33.2, lon: -97)
        XCTAssertTrue(m.ingest(f).reasons.contains(.impossibleSpeed))
        XCTAssertEqual(threat(m.assessment).threat, .spoofing)
    }
}

/// The almanac in the app, and the whole chain on it.
@MainActor
final class BundledAlmanacTests: XCTestCase {

    /// By design this fails on an old checkout. The answer is to run ios/Tools/fetch_gps_almanac.sh: past 90
    /// days the app can no longer call jamming, and nothing on the map says so.
    func testTheBundledAlmanacIsFresh() throws {
        let entry = try XCTUnwrap(GPSAlmanac.loadBundled().first, "no almanac in the app")
        let age = GPSAlmanac.ageDays(entry, at: Date())
        XCTAssertLessThan(age, 30, "run ios/Tools/fetch_gps_almanac.sh (see RELEASING.md)")
        XCTAssertGreaterThan(age, -14, "dated further ahead than an almanac ever is")
    }

    private func deliver(to m: AppModel, ago: Double, speed: Double, accuracy: Double = 6) {
        m.deviceLocation.locationManager(CLLocationManager(), didUpdateLocations: [
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 42.47, longitude: -71.29), altitude: 1500,
                       horizontalAccuracy: accuracy, verticalAccuracy: 8, course: 90, speed: speed,
                       timestamp: Date().addingTimeInterval(-ago))])
    }

    /// With the old almanac this read "degraded" for ever.
    func testAFixLostInFlightIsCalledJammingWithTheBundledAlmanac() {
        let m = AppModel()
        deliver(to: m, ago: 1, speed: 60)
        XCTAssertEqual(m.gpsThreat.threat, .none)
        m.deviceLocation.checkStaleness(now: Date().addingTimeInterval(40))
        XCTAssertEqual(m.gpsThreat.geometry, .good)
        XCTAssertEqual(m.gpsThreat.threat, .jamming)
    }

    func testAnIPadOnATableIsNotJammedWithTheBundledAlmanac() {
        let m = AppModel()
        for s in stride(from: 9.0, through: 1, by: -1) { deliver(to: m, ago: s, speed: -1, accuracy: 1_414) }
        XCTAssertEqual(m.gpsIntegrity.state, .unreliable)
        XCTAssertEqual(m.gpsThreat.threat, .degraded)
        XCTAssertTrue(m.showsGPSIntegrityBanner, "it still says the position is no good")
    }

    // MARK: closing the banner

    func testClosingAnEarlierBannerDoesNotHideJamming() {
        let m = AppModel()
        deliver(to: m, ago: 1, speed: 60)
        m.deviceLocation.checkStaleness(now: Date().addingTimeInterval(12))
        XCTAssertEqual(m.gpsIntegrity.state, .degraded)
        m.dismissGPSIntegrityBanner()
        XCTAssertFalse(m.showsGPSIntegrityBanner)
        m.deviceLocation.checkStaleness(now: Date().addingTimeInterval(40))
        XCTAssertEqual(m.gpsThreat.threat, .jamming)
        XCTAssertTrue(m.showsGPSIntegrityBanner)
        m.dismissGPSIntegrityBanner()
        m.deviceLocation.checkStaleness(now: Date().addingTimeInterval(45))
        XCTAssertFalse(m.showsGPSIntegrityBanner, "answered, and nothing new")
        deliver(to: m, ago: 0, speed: 60)
        XCTAssertNil(m.gpsThreatAcked, "recovered: the next one announces itself")
    }
}
