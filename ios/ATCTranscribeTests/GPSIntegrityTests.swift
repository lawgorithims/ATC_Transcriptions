import XCTest
@testable import ATCTranscribe

/// GPS integrity detectors: accuracy thresholds, staleness escalation, the spoofing tells (position
/// jump against a smooth velocity, impossible speed / acceleration, a software-generated fix), the
/// suspect latch, course/speed usability gating, the derived VSI, and the bounded history / event log.
///
/// Every fix is synthesized with an explicit timestamp and the monitor's `now` is injected, so these
/// are deterministic — no receiver, no clock, no waiting.
final class GPSIntegrityTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let home = Coord(lat: 33.0, lon: -97.0)

    /// A fix `dt` seconds after t0, `metresNorth` north of `home`, with the given reported ground speed.
    private func fix(dt: TimeInterval, metresNorth: Double = 0, accuracy: Double = 5,
                     speedMps: Double? = nil, speedAccuracyMps: Double? = 0.5,
                     courseDeg: Double? = 0, courseAccuracyDeg: Double? = 5,
                     altitudeM: Double? = nil, simulated: Bool = false) -> DeviceFix {
        let lat = home.lat + metresNorth / 111_320.0
        var f = DeviceFix(coord: Coord(lat: lat, lon: home.lon), altitudeMSLm: altitudeM,
                          groundSpeedMps: speedMps, courseDeg: courseDeg,
                          horizontalAccuracyM: accuracy)
        f.timestamp = t0.addingTimeInterval(dt)
        f.verticalAccuracyM = 5
        f.speedAccuracyMps = speedAccuracyMps
        f.courseAccuracyDeg = courseAccuracyDeg
        f.isSimulated = simulated
        return f
    }

    // MARK: - Baseline

    func testFirstGoodFixIsNominal() {
        let m = GPSIntegrityMonitor()
        XCTAssertEqual(m.assessment.state, .unknown, "no fix yet must not claim a state")
        let a = m.ingest(fix(dt: 0, speedMps: 60))
        XCTAssertEqual(a.state, .nominal)
        XCTAssertTrue(a.reasons.isEmpty)
        XCTAssertEqual(a.horizontalAccuracyM, 5)
        XCTAssertTrue(a.isTrustedForGuidance)
    }

    // MARK: - Accuracy

    func testAccuracyThresholds() {
        let m = GPSIntegrityMonitor()
        XCTAssertEqual(m.ingest(fix(dt: 0, accuracy: 29)).state, .nominal)
        XCTAssertEqual(m.ingest(fix(dt: 1, accuracy: 45)).state, .degraded)
        XCTAssertEqual(m.assessment.reasons, [.accuracyDegraded])
        // Three agreeing readings before the worst verdict — see `confirmUnreliableCount`.
        XCTAssertEqual(m.ingest(fix(dt: 2, accuracy: 250)).state, .degraded)
        XCTAssertEqual(m.ingest(fix(dt: 3, accuracy: 250)).state, .degraded)
        let blown = m.ingest(fix(dt: 4, accuracy: 250))
        XCTAssertEqual(blown.state, .unreliable)
        XCTAssertEqual(blown.reasons, [.accuracyUnusable])
        XCTAssertFalse(blown.isTrustedForGuidance, "a 250 m fix cannot fly a glidepath")
    }

    /// The reported in-flight fault, as a test. A single blown accuracy estimate is what CoreLocation
    /// emits while re-acquiring — under a wing in a turn, on a constellation handover — and it used to
    /// reach `.unreliable` on its own, which deleted the airplane, the track, the glide ring, terrain
    /// AGL and the storm alert until the next good fix.
    func testOneBadReadingDoesNotCondemnTheFix() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, accuracy: 5))
        let dip = m.ingest(fix(dt: 1, accuracy: 250))
        XCTAssertEqual(dip.state, .degraded, "one sample is a caution, not a verdict")
        XCTAssertEqual(m.ingest(fix(dt: 2, accuracy: 4)).state, .nominal, "and it clears at once")
    }

    /// Escalation needs three in a row; recovery needs one. Asymmetric on purpose: making a recovered
    /// receiver prove itself three times would leave a red banner up over a good fix.
    func testTheConfirmationRunResetsOnAnyGoodFix() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, accuracy: 250))
        m.ingest(fix(dt: 1, accuracy: 250))
        XCTAssertEqual(m.ingest(fix(dt: 2, accuracy: 4)).state, .nominal)
        XCTAssertEqual(m.ingest(fix(dt: 3, accuracy: 250)).state, .degraded,
                       "the run restarted — two before the gap do not count toward the next three")
        XCTAssertEqual(m.ingest(fix(dt: 4, accuracy: 250)).state, .degraded)
        XCTAssertEqual(m.ingest(fix(dt: 5, accuracy: 250)).state, .unreliable)
    }

    func testAccuracyRecoversToNominal() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, accuracy: 250))
        let back = m.ingest(fix(dt: 1, accuracy: 4))
        XCTAssertEqual(back.state, .nominal, "a recovered fix must clear — only suspect is latched")
    }

    // MARK: - Staleness

    func testStalenessEscalatesWithAge() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, speedMps: 60))
        XCTAssertEqual(m.tick(now: t0.addingTimeInterval(5)).state, .nominal)
        let warn = m.tick(now: t0.addingTimeInterval(12))
        XCTAssertEqual(warn.state, .degraded)
        XCTAssertEqual(warn.reasons, [.fixStale])
        // Age is measured, not a noisy reading, so it needs no confirming ticks the way accuracy does.
        XCTAssertEqual(m.tick(now: t0.addingTimeInterval(29)).state, .degraded)
        XCTAssertEqual(m.tick(now: t0.addingTimeInterval(31)).state, .unreliable,
                       "a long-gone fix is unusable, not merely coarse")
    }

    func testTickBeforeAnyFixStaysUnknown() {
        let m = GPSIntegrityMonitor()
        XCTAssertEqual(m.tick(now: t0.addingTimeInterval(600)).state, .unknown,
                       "never having had a fix is not the same as having lost one")
    }

    // MARK: - The forced verdict (DEBUG affordance)

    /// `--force-gps-integrity` has to reproduce the real consequences of a state, or demonstrating the
    /// fix with it would prove nothing about the fix.
    func testAForcedVerdictCarriesTheRealConsequencesAndSaysItIsForced() {
        let m = GPSIntegrityMonitor()
        let live = m.ingest(fix(dt: 0, speedMps: 60))
        XCTAssertFalse(live.isSimulatedVerdict)

        let coarse = GPSIntegrityMonitor.forcing(live, to: .unreliable)
        XCTAssertTrue(coarse.isSimulatedVerdict, "a pinned verdict must announce itself")
        XCTAssertEqual(coarse.state, .unreliable)
        XCTAssertFalse(coarse.isTrustedForGuidance)
        XCTAssertEqual(coarse.courseUsable, live.courseUsable, "the state marks the fix, it switches nothing off")
        // Widened so the 1-sigma ring is bigger than the symbol sitting on it.
        XCTAssertEqual(coarse.horizontalAccuracyM ?? 0, 250, accuracy: 0.001)

        let spoof = GPSIntegrityMonitor.forcing(live, to: .suspect)
        XCTAssertEqual(spoof.state, .suspect)
        XCTAssertEqual(spoof.horizontalAccuracyM, live.horizontalAccuracyM,
                       "a spoof reports excellent accuracy — that is part of what it looks like")
    }

    // MARK: - Odd readings
    //
    // The old rule called each of these spoofing from one pair of fixes and held it for a minute. That is the
    // banner a pilot reported as always on. What spoofing takes now is in GPSAlertTraceTests.

    func testAPositionJumpIsOneOddReading() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, metresNorth: 0, speedMps: 30))
        // 30 m/s allows ~90 m + slack; 300 m in 1 s is still under the envelope ceiling, so this
        // isolates the jump detector from the impossible-speed one.
        let jumped = m.ingest(fix(dt: 1, metresNorth: 300, speedMps: 30))
        XCTAssertEqual(jumped.state, .degraded)
        XCTAssertEqual(jumped.reasons, [.positionJump])
        XCTAssertFalse(jumped.isTrustedForGuidance)
        XCTAssertTrue(jumped.isJumpUnproven, "the flight recorder waits")
    }

    func testHonestMotionAtSpeedIsNotAJump() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, metresNorth: 0, speedMps: 100))
        let moved = m.ingest(fix(dt: 1, metresNorth: 100, speedMps: 100))   // exactly the reported travel
        XCTAssertEqual(moved.state, .nominal, "real motion matching the reported speed must not trip")
    }

    func testNoisyPositionAtPoorAccuracyIsNotAJump() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, metresNorth: 0, accuracy: 80, speedMps: 0))
        let noisy = m.ingest(fix(dt: 1, metresNorth: 150, accuracy: 80, speedMps: 0))
        XCTAssertFalse(noisy.reasons.contains(.positionJump),
                       "both accuracy radii are subtracted out — edge-of-fix noise is not a spoof")
    }

    func testImpossibleSpeedIsOneOddReading() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, metresNorth: 0, speedMps: 400))
        let warped = m.ingest(fix(dt: 1, metresNorth: 900, speedMps: 400))  // ~1750 kt implied
        XCTAssertTrue(warped.reasons.contains(.impossibleSpeed))
        XCTAssertEqual(warped.state, .degraded)
    }

    func testImpossibleAccelerationIsOneOddReading() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, speedMps: 10))
        let slammed = m.ingest(fix(dt: 1, metresNorth: 10, speedMps: 90))   // 80 m/s² ≈ 8 g
        XCTAssertTrue(slammed.reasons.contains(.impossibleAcceleration))
        XCTAssertEqual(slammed.state, .degraded)
    }

    func testASimulatedSourceIsSuspectOnceItLasts() {
        let m = GPSIntegrityMonitor()
        XCTAssertEqual(m.ingest(fix(dt: 0, speedMps: 50, simulated: true)).state, .degraded)
        for s in 1...10 { m.ingest(fix(dt: Double(s), metresNorth: Double(s) * 50, speedMps: 50, simulated: true)) }
        XCTAssertEqual(m.assessment.state, .suspect)
        XCTAssertEqual(m.assessment.reasons, [.simulatedSource])
    }

    /// A backgrounded app resuming produces a big position delta over a big time gap. That is a gap,
    /// not a teleport, and reporting it would cry wolf on every return to the app.
    func testLongGapIsNotAJump() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, metresNorth: 0, speedMps: 60))
        let resumed = m.ingest(fix(dt: 600, metresNorth: 300_000, speedMps: 60))
        XCTAssertFalse(resumed.reasons.contains(.positionJump))
        XCTAssertFalse(resumed.reasons.contains(.impossibleSpeed))
    }

    func testOutOfOrderFixIsDropped() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 10, metresNorth: 0, speedMps: 50))
        let stale = m.ingest(fix(dt: 2, metresNorth: 5000, speedMps: 50))   // a replayed cached location
        XCTAssertEqual(stale.state, .nominal, "a cached out-of-order fix must not be diffed as motion")
    }

    // MARK: - How long a doubt lasts

    func testADoubtLastsTenSecondsSoTheColourDoesNotFlicker() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, metresNorth: 0, speedMps: 30))
        XCTAssertEqual(m.ingest(fix(dt: 1, metresNorth: 400, speedMps: 30)).state, .degraded)
        XCTAssertEqual(m.ingest(fix(dt: 2, metresNorth: 430, speedMps: 30)).state, .degraded)
        for s in 3...11 { m.ingest(fix(dt: Double(s), metresNorth: 370 + Double(s) * 30, speedMps: 30)) }
        XCTAssertEqual(m.assessment.state, .nominal)
    }

    // MARK: - Course / speed usability

    func testCourseUnusableBelowTaxiSpeed() {
        let m = GPSIntegrityMonitor()
        let slow = m.ingest(fix(dt: 0, speedMps: 0.4))
        XCTAssertFalse(slow.courseUsable, "GPS course at a crawl is noise")
        XCTAssertTrue(slow.speedUsable)
        // Separate monitor: 0.4 → 30 m/s in one second is ~3 g and would (correctly) trip the
        // acceleration detector, which is a different test's subject.
        let moving = GPSIntegrityMonitor()
        XCTAssertTrue(moving.ingest(fix(dt: 0, speedMps: 30)).courseUsable)
    }

    func testWideCourseAndSpeedSigmaAreUnusable() {
        let m = GPSIntegrityMonitor()
        let a = m.ingest(fix(dt: 0, speedMps: 50, speedAccuracyMps: 9, courseAccuracyDeg: 40))
        XCTAssertFalse(a.courseUsable)
        XCTAssertFalse(a.speedUsable)
    }

    func testAPoorPositionKeepsItsCourseSpeedAndClimb() {
        let m = GPSIntegrityMonitor()
        // They are judged by their own accuracy. A wide position often comes with a good speed.
        for s in 0...4 { m.ingest(fix(dt: Double(s), metresNorth: Double(s) * 50, accuracy: 400, speedMps: 50, altitudeM: 900)) }
        XCTAssertEqual(m.assessment.state, .unreliable)
        XCTAssertTrue(m.assessment.courseUsable)
        XCTAssertTrue(m.assessment.speedUsable)
        XCTAssertNotNil(m.assessment.verticalSpeedFpm)
        let late = m.tick(now: t0.addingTimeInterval(20))
        XCTAssertFalse(late.courseUsable, "once the fixes stop they are about the past")
        XCTAssertFalse(late.speedUsable)
        XCTAssertNil(late.verticalSpeedFpm)
    }

    // MARK: - Derived VSI

    func testVerticalSpeedNeedsTheBaseline() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, speedMps: 50, altitudeM: 300))
        XCTAssertNil(m.ingest(fix(dt: 1, metresNorth: 50, speedMps: 50, altitudeM: 300)).verticalSpeedFpm,
                     "differencing adjacent 1 Hz fixes would be pure noise")
        // The baseline is the NEAREST fix at least 3 s old — the dt=1 one, not dt=0.
        // +30.48 m (100 ft) over that 5 s span = 1200 fpm.
        let vs = m.ingest(fix(dt: 6, metresNorth: 300, speedMps: 50, altitudeM: 330.48)).verticalSpeedFpm
        XCTAssertEqual(try XCTUnwrap(vs), 1200, accuracy: 1)
    }

    func testVerticalSpeedIsNilWithoutAltitude() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, speedMps: 50))
        XCTAssertNil(m.ingest(fix(dt: 6, metresNorth: 300, speedMps: 50)).verticalSpeedFpm)
    }

    // MARK: - Bounds and events

    func testHistoryAndEventLogStayBounded() {
        let m = GPSIntegrityMonitor()
        for i in 0..<400 {                                   // bounded loop (rule 2)
            let bad = i % 2 == 0
            m.ingest(fix(dt: Double(i), metresNorth: Double(i) * 50,
                         accuracy: bad ? 300 : 4, speedMps: 50))
        }
        XCTAssertLessThanOrEqual(m.events.count, GPSIntegrityMonitor.maxEvents)
        XCTAssertGreaterThan(m.events.count, 0, "state changes must be recorded")
    }

    func testEventsRecordTransitionsOnly() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, accuracy: 4, speedMps: 50))
        m.ingest(fix(dt: 1, accuracy: 4, speedMps: 50))
        XCTAssertEqual(m.events.count, 1, "unknown → nominal only; a steady state logs nothing further")
        m.ingest(fix(dt: 2, accuracy: 60, speedMps: 50))
        XCTAssertEqual(m.events.count, 2)
        XCTAssertEqual(m.events.last?.from, .nominal)
        XCTAssertEqual(m.events.last?.to, .degraded)
        XCTAssertEqual(m.events.last?.reasons, [.accuracyDegraded])
    }

    func testResetClearsEverything() {
        let m = GPSIntegrityMonitor()
        m.ingest(fix(dt: 0, accuracy: 300, speedMps: 50))
        m.reset()
        XCTAssertEqual(m.assessment.state, .unknown)
        XCTAssertTrue(m.events.isEmpty)
        XCTAssertNil(m.lastFix)
    }

    // MARK: - Fix widening

    func testGeoidUndulationAndUnitConversions() {
        var f = DeviceFix(coord: home, altitudeMSLm: 300, groundSpeedMps: 51.44,
                          courseDeg: nil, horizontalAccuracyM: 5)
        f.timestamp = t0
        f.altitudeEllipsoidalM = 292.5
        XCTAssertEqual(try XCTUnwrap(f.altitudeMSLft), 984.25, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(f.groundSpeedKt), 100, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(f.geoidUndulationFt), -24.6, accuracy: 0.2,
                       "ellipsoidal − MSL is why GPS and baro altitude disagree")
    }

    func testReasonTextIsWorstFirst() {
        let m = GPSIntegrityMonitor()
        for s in 0...2 { m.ingest(fix(dt: Double(s), accuracy: 45, speedMps: 0)) }
        for s in 3...5 { m.ingest(fix(dt: Double(s), accuracy: 250, speedMps: 0)) }
        let both = m.ingest(fix(dt: 6, metresNorth: 2_000, accuracy: 250, speedMps: 0))
        XCTAssertEqual(both.reasons.first, .accuracyUnusable, "the worst reason leads")
        XCTAssertTrue(both.reasons.contains(.positionJump))
    }
}
