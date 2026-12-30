import XCTest
@testable import ATCTranscribe

/// The fetch → decode → motion → forecast plumbing, end to end through real GRIB2/PNG bytes built by
/// `GribFixture`, with the network replaced by `ScriptedFetcher`.
final class RainNowcastServiceTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_793_753_700)
    private let target = Coord(lat: 35, lon: -97)

    /// Network seam: hands out pre-built frames and counts downloads.
    private actor ScriptedFetcher: MRMSFetching {
        var frames: [MRMSFrame]
        var payloads: [URL: Data]
        var failWith: Error?
        func publish(_ f: [MRMSFrame]) { frames = f }

        private(set) var downloads = 0
        private(set) var listings = 0

        init(frames: [MRMSFrame], payloads: [URL: Data], failWith: Error? = nil) {
            self.frames = frames; self.payloads = payloads; self.failWith = failWith
        }

        func latestFrames(product: String) async throws -> [MRMSFrame] {
            listings += 1
            if let failWith { throw failWith }
            return frames
        }

        func frame(_ frame: MRMSFrame) async throws -> Data {
            downloads += 1
            guard let d = payloads[frame.url] else { throw URLError(.fileDoesNotExist) }
            return d
        }
    }

    /// A small MRMS-shaped reflectivity message (R = −9990, D = 1, so X = dBZ·10 + 9990) on a 0.05°
    /// grid over 33.25–36.75° N, 99–95° W. Rain fills longitudes `rainLon` at every latitude.
    private func reflectivity(rainLon: ClosedRange<Double>?, dbz: Double = 35) -> Data {
        let d = 0.05, ni = 81, nj = 71
        let north = 36.75, west = -99.0
        let dryX = UInt16(-99 * 10 + 9990), wetX = UInt16(dbz * 10 + 9990)
        var rows: [[UInt16]] = []
        for j in 0..<nj {                                   // row 0 is the NORTHERNMOST (scan mode 0x00)
            _ = j
            var row: [UInt16] = []
            for i in 0..<ni {
                let lon = west + Double(i) * d
                row.append(rainLon.map { $0.contains(lon) } == true ? wetX : dryX)
            }
            rows.append(row)
        }
        let png = PNGFixture.grey(rows: rows, bitDepth: 16, filters: [UInt8](repeating: 0, count: nj))
        return GribFixture.message(ni: ni, nj: nj, la1: north, lo1: 360 + west, dLat: d, dLon: d,
                                   scanMode: 0x00, r: -9_990, e: 0, d: 1, payload: png)
    }

    private func frame(_ minutesAgo: Double) -> MRMSFrame {
        let at = now.addingTimeInterval(-minutesAgo * 60)
        let url = URL(string: "https://example.invalid/f-\(Int(minutesAgo)).grib2") ?? URL(fileURLWithPath: "/")
        return MRMSFrame(url: url,
                         at: at, bytes: 1_000_000)
    }

    private func service(_ fetcher: ScriptedFetcher) -> RainNowcastService {
        var cfg = RainNowcastService.Config()
        cfg.fetcher = fetcher
        let fixed = now
        return RainNowcastService(config: cfg, now: { fixed }, onOwnship: { _ in })
    }

    // MARK: - the baseline frame

    func testTheBaselineIsTheFrameClosestToTenMinutesOlder() async {
        let fetcher = ScriptedFetcher(frames: [], payloads: [:])
        let s = service(fetcher)
        let frames = [frame(18), frame(12), frame(10), frame(6), frame(2), frame(0)]
        let pick = await s.baseline(frames, newest: frame(0))
        XCTAssertEqual(pick, frame(10))
    }

    func testNoBaselineWhenEveryFrameIsTooCloseOrTooOld() async {
        let s = service(ScriptedFetcher(frames: [], payloads: [:]))
        let pick = await s.baseline([frame(30), frame(4), frame(2), frame(0)], newest: frame(0))
        XCTAssertNil(pick, "4 min is too short a baseline and 30 min too long")
    }

    // MARK: - end to end

    /// Rain 0.1° (≈ 4.9 NM) further east than ten minutes ago, ~0.3–0.5° west of the target: the
    /// service must measure a westerly and forecast a start.
    func testAMovingBandIsTrackedAndForecastToArrive() async throws {
        let old = frame(10), new = frame(0)
        let fetcher = ScriptedFetcher(frames: [old, new], payloads: [
            old.url: reflectivity(rainLon: -97.6 ... -97.4),
            new.url: reflectivity(rainLon: -97.5 ... -97.3),
        ])
        let s = service(fetcher)
        let r = await s.nowcast(at: target)
        let m = try XCTUnwrap(r.motion, "two frames 10 min apart should give a vector")
        XCTAssertEqual(m.movingFromDeg, 270, accuracy: 10)
        XCTAssertEqual(r.confidence, .tracked)
        guard case let .starts(start, _) = r.status else { return XCTFail("expected a start, got \(r.status)") }
        XCTAssertGreaterThan(start, 15)
        XCTAssertLessThan(start, 45)
        let downloads = await fetcher.downloads
        XCTAssertEqual(downloads, 2)
    }

    func testANearbyPointReusesTheCachedWindows() async {
        let old = frame(10), new = frame(0)
        let fetcher = ScriptedFetcher(frames: [old, new], payloads: [
            old.url: reflectivity(rainLon: nil), new.url: reflectivity(rainLon: nil),
        ])
        let s = service(fetcher)
        _ = await s.nowcast(at: target)
        let r = await s.nowcast(at: Coord(lat: 35.1, lon: -97.1))
        XCTAssertEqual(r.status, .noneNextHour)
        let downloads = await fetcher.downloads
        XCTAssertEqual(downloads, 2, "the second point sits inside the first window's inner box")
        let cached = await s.cachedWindowCount
        XCTAssertEqual(cached, 2)
    }

    /// Two places polled every five minutes for an hour cost one frame each per poll. The baseline from
    /// ten minutes ago must still be in the ring, or every poll downloads two.
    func testTwoPolledPlacesReuseTheirBaselineFrames() async {
        let dryFrame = reflectivity(rainLon: nil)
        let all = (0...40).map { frame(Double($0) * 2) }                 // every 2 min, 80 min back
        let fetcher = ScriptedFetcher(frames: [], payloads: Dictionary(uniqueKeysWithValues: all.map { ($0.url, dryFrame) }))
        var cfg = RainNowcastService.Config()
        cfg.fetcher = fetcher
        cfg.maxFrameAge = 2 * 3600                                       // the clock is fixed; frames advance
        let fixed = now
        let s = RainNowcastService(config: cfg, now: { fixed }, onOwnship: { _ in })
        for poll in 0...12 {
            let age = Double(60 - poll * 5)
            await fetcher.publish(all.filter { fixed.timeIntervalSince($0.at) >= age * 60 })
            _ = await s.nowcast(at: target)
            _ = await s.nowcast(at: Coord(lat: 34, lon: -96))
        }
        let downloads = await fetcher.downloads
        XCTAssertEqual(downloads, 2 * (13 + 2), "one per poll, plus a baseline for each of the first two")
    }

    func testOnlyOneFrameMeansPersistenceNotFailure() async {
        let new = frame(0)
        let fetcher = ScriptedFetcher(frames: [new], payloads: [new.url: reflectivity(rainLon: -97.2 ... -96.8)])
        let r = await service(fetcher).nowcast(at: target)
        XCTAssertEqual(r.status, .rainingNow(endsInMin: nil))
        XCTAssertEqual(r.confidence, .persistence)
    }

    // MARK: - failures say why

    func testOutsideTheUSNeverTouchesTheNetwork() async {
        let fetcher = ScriptedFetcher(frames: [], payloads: [:])
        let r = await service(fetcher).nowcast(at: Coord(lat: 48.85, lon: 2.35))
        XCTAssertEqual(r.status, .unavailable("Rain nowcast covers the contiguous US only"))
        let listings = await fetcher.listings
        XCTAssertEqual(listings, 0)
    }

    func testStaleFramesAreRefused() async {
        let old = frame(40)
        let fetcher = ScriptedFetcher(frames: [old], payloads: [old.url: reflectivity(rainLon: nil)])
        let r = await service(fetcher).nowcast(at: target)
        XCTAssertEqual(r.status, .unavailable("Radar is out of date"))
    }

    func testAnUndecodableFrameSaysSo() async {
        let new = frame(0)
        let fetcher = ScriptedFetcher(frames: [new], payloads: [new.url: Data("not grib".utf8)])
        let r = await service(fetcher).nowcast(at: target)
        XCTAssertEqual(r.status, .unavailable("Radar frame could not be decoded"))
    }

    func testANetworkErrorIsReportedNotSwallowed() async {
        let fetcher = ScriptedFetcher(frames: [], payloads: [:], failWith: URLError(.notConnectedToInternet))
        let r = await service(fetcher).nowcast(at: target)
        guard case let .unavailable(reason) = r.status else { return XCTFail("expected unavailable") }
        XCTAssertTrue(reason.hasPrefix("Radar unavailable"), reason)
    }
}
