import XCTest
@testable import ATCTranscribe

/// The next-hour rain forecast at a point.
///
/// Windows are synthetic MRMS reflectivity on a 0.01° grid centred on a point in Oklahoma (inside the
/// CONUS domain the forecast requires). Rain is painted by distance EAST of the target in NM, using the
/// same cos(latitude) the forecast uses, so expected minutes are arithmetic on the painted geometry.
final class RainNowcastTests: XCTestCase {

    private let target = Coord(lat: 35, lon: -97)
    private let noon = Date(timeIntervalSince1970: 1_793_753_700)
    private let dry: Float = -99        // MRMS "covered, no echo"
    private let noCoverage: Float = -999

    /// A ±1.5° window around `target`. `paint(xEastNm, yNorthNm)` returns the dBZ for that point.
    private func window(background: Float = -99,
                        paint: (Double, Double) -> Float? = { _, _ in nil }) -> Grib2Decoder.Window {
        let d = 0.01, half = 1.5
        let n = Int((2 * half / d).rounded()) + 1
        let minLat = target.lat - half, minLon = target.lon - half
        let nmPerCol = d * 60 * cos(target.lat * .pi / 180), nmPerRow = d * 60
        var values = [Float](repeating: background, count: n * n)
        let mid = (n - 1) / 2
        for j in 0..<n {
            for i in 0..<n {
                if let v = paint(Double(i - mid) * nmPerCol, Double(j - mid) * nmPerRow) {
                    values[j * n + i] = v
                }
            }
        }
        return Grib2Decoder.Window(referenceTime: nil, discipline: 209, paramCategory: 3,
                                   paramNumber: 57, levelType: 102, levelValue: 500,
                                   ni: n, nj: n, minLat: minLat, minLon: minLon,
                                   dLat: d, dLon: d, values: values)
    }

    private func westerly(_ kt: Double) -> RadarCellFinder.FieldMotion {
        RadarCellFinder.FieldMotion(movingFromDeg: 270, motionKt: kt, overlap: 0.9, sharpness: 3)
    }

    // MARK: - timing

    /// A band 20–26 NM west of the target, moving east at 30 kt, reaches it at 40 min and clears at 52.
    func testABandUpwindStartsAndStopsWhenItsEdgesArrive() throws {
        let w = window { x, _ in (x >= -26 && x <= -20) ? 35 : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(30), at: target, now: noon)
        guard case let .starts(start, end) = r.status else { return XCTFail("expected a start, got \(r.status)") }
        XCTAssertEqual(Double(start), 40, accuracy: 3, "leading edge 20 NM away at 30 kt")
        XCTAssertEqual(Double(try XCTUnwrap(end)), 52, accuracy: 4, "trailing edge 26 NM away at 30 kt")
        XCTAssertEqual(r.peak, .moderate)
        XCTAssertEqual(r.confidence, .tracked)
    }

    /// ⚠️ THE SIGN TEST. The same band DOWNWIND (east of the target) is moving away: no rain.
    func testABandDownwindNeverArrives() {
        let w = window { x, _ in (x >= 20 && x <= 26) ? 35 : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(30), at: target, now: noon)
        XCTAssertEqual(r.status, .noneNextHour, "rain east of us moving east is leaving, not coming")
    }

    /// The frame's age is part of the lead time: a 10-minute-old frame brings the band 10 minutes closer.
    func testFrameAgeIsCountedAsElapsedMotion() throws {
        let w = window { x, _ in (x >= -26 && x <= -20) ? 35 : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(30), at: target,
                                     now: noon.addingTimeInterval(600))
        guard case let .starts(start, _) = r.status else { return XCTFail("expected a start") }
        XCTAssertEqual(Double(start), 30, accuracy: 3)
    }

    func testRainOverheadWithNoMotionIsRainingNowWithNoEnd() {
        let w = window { x, y in (x * x + y * y <= 30 * 30) ? 42 : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: nil, at: target, now: noon)
        XCTAssertEqual(r.status, .rainingNow(endsInMin: nil))
        XCTAssertEqual(r.peak, .heavy)
        XCTAssertEqual(r.confidence, .persistence, "no vector means persistence, and it says so")
        XCTAssertNil(r.motion)
    }

    /// ⚠️ NO VECTOR, NO TIMES. Rain 10 NM away with no measured motion must not become "starts in ~N
    /// min" — that is what a disc growing with time produced on live data. It is reported as distance.
    func testPersistenceNeverInventsAStartTime() throws {
        let w = window { x, y in (x * x + y * y >= 10 * 10 && x * x + y * y <= 25 * 25) ? 35 : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: nil, at: target, now: noon)
        XCTAssertEqual(r.status, .noneNextHour)
        XCTAssertEqual(try XCTUnwrap(r.nearbyRainNm), 10, accuracy: 1)
        XCTAssertEqual(RainNowcastText.headline(r), "No precipitation on radar here · nearest 10 NM away, direction unclear")
    }

    func testPersistenceRainNowGivesNoEndTime() {
        let w = window { _, _ in 25 }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: nil, at: target, now: noon)
        XCTAssertEqual(RainNowcastText.headline(r), "Light precipitation now · motion unclear, no end time")
    }

    func testRainOverheadMovingOffEndsWhenTheTrailingEdgePasses() throws {
        // Rain from 4 NM west to 30 NM east, moving east at 30 kt: the dry air 4 NM upwind arrives at ~8 min.
        let w = window { x, _ in (x >= -4 && x <= 30) ? 28 : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(30), at: target, now: noon)
        guard case let .rainingNow(end) = r.status else { return XCTFail("expected rain now, got \(r.status)") }
        XCTAssertEqual(Double(try XCTUnwrap(end)), 8, accuracy: 3)
        XCTAssertEqual(r.peak, .light)
    }

    func testADryWindowIsNoRain() {
        let r = RainNowcast.forecast(window: window(), frameAt: noon, motion: westerly(20), at: target, now: noon)
        XCTAssertEqual(r.status, .noneNextHour)
        XCTAssertEqual(r.samples.count, RainNowcast.horizonMin + 1)
        XCTAssertTrue(r.samples.allSatisfy { $0.known })
    }

    // MARK: - what is not rain

    /// ⚠️ −999 IS "NO RADAR", NOT "DRY". Reading it as dry would promise a dry hour over the Gulf.
    func testNoCoverageIsUnavailableNotDry() {
        let r = RainNowcast.forecast(window: window(background: noCoverage), frameAt: noon,
                                     motion: nil, at: target, now: noon)
        XCTAssertEqual(r.status, .unavailable("No radar coverage here"))
    }

    func testNaNIsNeverRain() {
        let r = RainNowcast.forecast(window: window(background: .nan), frameAt: noon,
                                     motion: nil, at: target, now: noon)
        if case .unavailable = r.status { return }
        XCTFail("NaN must read as unknown, got \(r.status)")
    }

    func testWeakEchoBelowTwentyDBZIsNotRain() {
        let w = window { _, _ in 15 }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: nil, at: target, now: noon)
        XCTAssertEqual(r.status, .noneNextHour)
    }

    func testOutsideTheUSIsUnavailable() {
        let r = RainNowcast.forecast(window: window(), frameAt: noon, motion: nil,
                                     at: Coord(lat: 51.5, lon: -0.1), now: noon)
        XCTAssertEqual(r.status, .unavailable("Rain nowcast covers the contiguous US only"))
    }

    func testAStaleFrameIsUnavailable() {
        let r = RainNowcast.forecast(window: window(), frameAt: noon, motion: nil, at: target,
                                     now: noon.addingTimeInterval(30 * 60))
        XCTAssertEqual(r.status, .unavailable("Radar is out of date"))
    }

    // MARK: - hysteresis

    private func samples(_ rain: [Bool]) -> [RainNowcast.Sample] {
        rain.enumerated().map { RainNowcast.Sample(minute: $0.offset, dbz: $0.element ? 30 : 0,
                                                   coverage: $0.element ? 1 : 0, known: true) }
    }

    func testASingleWetMinuteDoesNotStartRain() {
        var rain = [Bool](repeating: false, count: 61)
        rain[10] = true
        XCTAssertEqual(RainNowcast.classify(samples(rain)), .noneNextHour)
    }

    func testAOneMinuteDryGapDoesNotStopRain() {
        var rain = [Bool](repeating: false, count: 61)
        for k in 10..<40 { rain[k] = true }
        rain[20] = false
        XCTAssertEqual(RainNowcast.classify(samples(rain)), .starts(inMin: 10, endsInMin: 40))
    }

    func testRainArrivingAtTheHorizonStillCounts() {
        var rain = [Bool](repeating: false, count: 61)
        rain[60] = true
        XCTAssertEqual(RainNowcast.classify(samples(rain)), .starts(inMin: 60, endsInMin: nil))
    }

    // MARK: - minutes with no coverage

    /// Dry here, but coverage ends 8 NM upwind at 40 kt: the hour is not dry, it is mostly unknown.
    func testDryThenNoCoverageIsNotADryHour() {
        let w = window { x, _ in x < -8 ? self.noCoverage : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(40), at: target, now: noon)
        guard case let .unavailable(why) = r.status else { return XCTFail("expected unknown, got \(r.status)") }
        XCTAssertTrue(why.hasPrefix("No precipitation on radar for the next "), why)
        XCTAssertTrue(why.hasSuffix("min, unknown after that"), why)
        XCTAssertNotNil(r.frameAt, "a coverage gap is not a failed fetch")
    }

    func testRainThenNoCoverageHasNoEndTime() {
        let w = window { x, _ in x < -8 ? self.noCoverage : 32 }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(40), at: target, now: noon)
        XCTAssertEqual(r.status, .rainingNow(endsInMin: nil))
        let h = RainNowcastText.headline(r)
        XCTAssertTrue(h.contains("end time unknown"), h)
        XCTAssertFalse(h.contains("continuing"), h)
    }

    func testAStopSeenOnRadarBeforeTheGapIsKept() {
        let s = (0...60).map { RainNowcast.Sample(minute: $0, dbz: $0 < 10 ? 30 : 0,
                                                  coverage: $0 < 10 ? 1 : 0, known: $0 < 30) }
        XCTAssertEqual(RainNowcast.classify(s), .rainingNow(endsInMin: 10))
    }

    /// Dry to minute 9, no coverage to 39, precipitation from 40: it could start any time after 9.
    func testAGapBeforeTheStartSaysItCouldBeSooner() {
        func headline(gap: Bool) -> String {
            let s = (0...60).map { RainNowcast.Sample(minute: $0, dbz: $0 >= 40 ? 25 : 0, coverage: $0 >= 40 ? 1 : 0,
                                                      known: !(gap && (10..<40).contains($0))) }
            let status = RainNowcast.classify(s)
            XCTAssertEqual(status, .starts(inMin: 40, endsInMin: nil))
            return RainNowcastText.headline(RainNowcast.Result(
                status: status, samples: s, peak: RainNowcast.peakBand(s, status), frameAt: noon,
                motion: westerly(30), confidence: .tracked, computedAt: noon))
        }
        XCTAssertEqual(headline(gap: true), "Light precipitation by ~40 min or sooner (gap in radar coverage)")
        XCTAssertEqual(headline(gap: false), "Light precipitation starting in ~40 min")
    }

    // MARK: - ageing between refreshes

    private func bandUpwind() -> RainNowcast.Result {
        let w = window { x, _ in (x >= -10 && x <= -3) ? 35 : nil }       // arrives at about 6 min
        return RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(30), at: target, now: noon)
    }

    func testTheStartCountsDownAndThenTheBannerGoes() throws {
        let r = bandUpwind()
        guard case let .starts(first, _) = r.status else { return XCTFail("expected a start, got \(r.status)") }
        XCTAssertTrue((3...6).contains(first), "start at \(first)")
        let later = try XCTUnwrap(RainNowcast.banner(r, now: noon.addingTimeInterval(125), leadMin: 15))
        guard case let .starts(second, _) = later.status else { return XCTFail("still ahead") }
        XCTAssertEqual(second, first - 2)
        XCTAssertNil(RainNowcast.banner(r, now: noon.addingTimeInterval(Double(first) * 60), leadMin: 15),
                     "the start time has passed")
    }

    func testAnOldAnswerIsNotShown() {
        let r = bandUpwind()
        XCTAssertNotNil(RainNowcast.aged(r, now: noon.addingTimeInterval(6 * 60)))
        XCTAssertNil(RainNowcast.aged(r, now: noon.addingTimeInterval(8 * 60)))
        let failed = RainNowcast.Result.unavailable("Radar is out of date")
        XCTAssertEqual(RainNowcast.aged(failed, now: noon), failed)
    }

    func testAStartBeyondTheLeadTimeHasNoBanner() {
        XCTAssertNil(RainNowcast.banner(bandUpwind(), now: noon, leadMin: 2))
    }

    // MARK: - when the banner applies

    func testNoBannerForAMovingAircraft() {
        XCTAssertFalse(AppModel.isTooFastForRainBanner(groundSpeedKt: nil))
        XCTAssertFalse(AppModel.isTooFastForRainBanner(groundSpeedKt: 20))
        XCTAssertTrue(AppModel.isTooFastForRainBanner(groundSpeedKt: 150))
    }

    func testAFailedFetchDoesNotBringBackADismissedBanner() {
        func forecast(_ w: Grib2Decoder.Window) -> RainNowcast.Result {
            RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(40), at: target, now: noon)
        }
        XCTAssertFalse(AppModel.rearmsRainBanner(.unavailable("Radar unavailable")))
        XCTAssertFalse(AppModel.rearmsRainBanner(forecast(window(background: noCoverage))))
        XCTAssertFalse(AppModel.rearmsRainBanner(bandUpwind()))
        XCTAssertTrue(AppModel.rearmsRainBanner(forecast(window())))
        XCTAssertTrue(AppModel.rearmsRainBanner(forecast(window { _, _ in 30 })))
    }

    /// Near the edge of coverage every dry forecast ends in unknown minutes; it still ends a dismissal.
    func testADryForecastWithACoverageGapRearmsTheBanner() {
        let w = window { x, _ in x < -8 ? self.noCoverage : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(40), at: target, now: noon)
        guard case .unavailable = r.status else { return XCTFail("expected unknown, got \(r.status)") }
        XCTAssertTrue(AppModel.rearmsRainBanner(r))
    }

    // MARK: - motion on reflectivity

    /// The echo-top tracker reused on ordinary rain: a 20+ dBZ field moved east reads FROM 270.
    func testFieldMotionTracksReflectivityWithADBZMask() throws {
        let before = window { x, y in (x >= -20 && x <= -5 && abs(y) <= 15) ? 30 : nil }
        let after = window { x, y in (x >= -15 && x <= 0 && abs(y) <= 15) ? 30 : nil }   // 5 NM east
        var cfg = RadarCellFinder.Config()
        cfg.minMotionKt = 3
        let m = try XCTUnwrap(RadarCellFinder.fieldMotion(current: after, currentAt: noon.addingTimeInterval(600),
                                                          previous: before, previousAt: noon,
                                                          config: cfg, isEcho: { $0 >= 20 }))
        XCTAssertEqual(m.movingFromDeg, 270, accuracy: 5)
        XCTAssertEqual(m.motionKt, 30, accuracy: 4, "5 NM in 10 minutes")
    }

    /// Widespread light rain with a few heavier cores: tracking falls to the cores, which move.
    func testTrackingUsesTheHeavierCoresWhenTheyAreThere() throws {
        let cores: (Double, Double, Double) -> Float? = { x, y, shift in
            let cx = x - shift
            if (abs(cx + 10) <= 4 && abs(y) <= 4) || (abs(cx - 8) <= 3 && abs(y - 12) <= 3) { return 40 }
            return abs(y) <= 60 ? 22 : nil
        }
        let before = window { x, y in cores(x, y, 0) }
        let after = window { x, y in cores(x, y, 5) }
        let m = try XCTUnwrap(RainNowcastService.trackedMotion(current: after, at: noon.addingTimeInterval(600),
                                                               previous: before, previousAt: noon,
                                                               config: RadarCellFinder.Config()))
        XCTAssertEqual(m.movingFromDeg, 270, accuracy: 6)
        XCTAssertEqual(m.motionKt, 30, accuracy: 5)
    }

    func testTheDefaultMaskStillIgnoresReflectivity() {
        // 30 dBZ read as an echo top is 30 km, which the default mask WOULD accept — so the mask must be
        // explicit for reflectivity. This guards against someone dropping `isEcho` at the call site and
        // getting a vector that happens to look plausible: here the frames are dry, so both say nil.
        XCTAssertNil(RadarCellFinder.fieldMotion(current: window(), currentAt: noon.addingTimeInterval(600),
                                                 previous: window(), previousAt: noon))
    }

    // MARK: - words

    func testMinutesAreExactToTwentyThenRoundedToFive() {
        XCTAssertEqual(RainNowcastText.minutes(0), "now")
        XCTAssertEqual(RainNowcastText.minutes(12), "~12 min")
        XCTAssertEqual(RainNowcastText.minutes(20), "~20 min")
        XCTAssertEqual(RainNowcastText.minutes(37), "~35 min")
        XCTAssertEqual(RainNowcastText.minutes(38), "~40 min")
    }

    /// "Now" is minute 0, not the worst minute of the hour.
    func testHeadlineNamesTheIntensityAtTheStartThenWhatItBecomes() {
        let w = window { x, _ in x < -14 ? 45 : 24 }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(30), at: target, now: noon)
        XCTAssertEqual(RainNowcastText.headline(r),
                       "Light precipitation now, becoming heavy, continuing past the next hour")
        XCTAssertEqual(r.peak, .heavy)
    }

    /// Radar cannot tell rain from snow, so no condition is called rain.
    func testNoConditionIsCalledRain() {
        for b in [RainNowcast.Band.none, .light, .moderate, .heavy, .intense] {
            XCTAssertFalse(b.label.lowercased().contains("rain"), b.label)
        }
        let dryHour = RainNowcast.forecast(window: window(), frameAt: noon, motion: westerly(20), at: target, now: noon)
        XCTAssertEqual(RainNowcastText.headline(dryHour), "No precipitation on radar for the next hour")
    }

    func testHeadlineNamesIntensityAndTimes() {
        let w = window { x, _ in (x >= -26 && x <= -20) ? 35 : nil }
        let r = RainNowcast.forecast(window: w, frameAt: noon, motion: westerly(30), at: target, now: noon)
        let h = RainNowcastText.headline(r)
        XCTAssertTrue(h.hasPrefix("Moderate precipitation starting in ~"), h)
        XCTAssertTrue(h.contains("easing"), h)
        XCTAssertEqual(RainNowcastText.motion(r), "Echoes moving from 270° at 30 kt")
    }
}
