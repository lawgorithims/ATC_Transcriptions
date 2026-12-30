import XCTest
@testable import ATCTranscribe

/// Storm motion measured from a moving aircraft, whose radar window is cut from a different place each time.
final class RadarMotionInFlightTests: XCTestCase {

    private let noon = Date(timeIntervalSince1970: 1_793_753_700)

    /// A window onto one fixed 0.01° field, `rows` and `cols` in from its corner. The storms are given in the
    /// field's own cells. Near the equator, so a cell is 0.6 NM each way.
    private func window(rows: Double, cols: Double, storm: (j: Range<Int>, i: Range<Int>), n: Int = 120) -> Grib2Decoder.Window {
        var v = [Float](repeating: -1, count: n * n)
        for j in 0..<n {
            for i in 0..<n where storm.j.contains(j + Int(rows)) && storm.i.contains(i + Int(cols)) { v[j * n + i] = 12 }
        }
        return Grib2Decoder.Window(referenceTime: nil, discipline: 209, paramCategory: 3, paramNumber: 45,
                                   levelType: 102, levelValue: 500, ni: n, nj: n,
                                   minLat: rows * 0.01, minLon: cols * 0.01, dLat: 0.01, dLon: 0.01, values: v)
    }

    private func motion(_ now: Grib2Decoder.Window, _ before: Grib2Decoder.Window) -> RadarCellFinder.FieldMotion? {
        RadarCellFinder.fieldMotion(current: now, currentAt: noon.addingTimeInterval(600), previous: before, previousAt: noon)
    }

    /// The storm moves one way while the aircraft goes each of eight others. The answer is the storm's.
    func testTheAircraftsOwnMovementDoesNotChangeTheAnswer() throws {
        let storms: [(dj: Int, di: Int, from: Double)] = [(0, 12, 270), (0, -12, 90), (12, 0, 180), (-12, 0, 0), (9, 9, 225)]
        for s in storms {
            let before = window(rows: 100, cols: 100, storm: (150..<175, 145..<175))
            let moved = (j: (150 + s.dj)..<(175 + s.dj), i: (145 + s.di)..<(175 + s.di))
            let still = try XCTUnwrap(motion(window(rows: 100, cols: 100, storm: moved), before))
            for (dr, dc) in [(20, 0), (-20, 0), (0, 20), (0, -20), (20, 20), (-20, 20), (20, -20), (-20, -20)] {
                let m = try XCTUnwrap(motion(window(rows: 100 + Double(dr), cols: 100 + Double(dc), storm: moved), before),
                                      "storm \(s), aircraft \(dr),\(dc)")
                let off = abs((m.movingFromDeg - s.from + 540).truncatingRemainder(dividingBy: 360) - 180)
                XCTAssertLessThan(off, 1.5, "storm \(s), aircraft \(dr),\(dc)")
                XCTAssertEqual(m.motionKt, still.motionKt, accuracy: 0.5)
            }
        }
    }

    func testWindowsNotOnOneGridOrFarApartAreRefused() {
        let storm = (j: 150..<175, i: 145..<175)
        let before = window(rows: 100, cols: 100, storm: storm)
        XCTAssertNil(RadarCellFinder.gridOffset(of: window(rows: 100.4, cols: 100, storm: storm), from: before))
        XCTAssertNil(RadarCellFinder.gridOffset(of: window(rows: 161, cols: 100, storm: storm), from: before))
        XCTAssertNil(RadarCellFinder.gridOffset(of: window(rows: 1e30, cols: 100, storm: (0..<0, 0..<0), n: 0), from: before))
        XCTAssertEqual(RadarCellFinder.gridOffset(of: window(rows: 160, cols: 90, storm: storm), from: before),
                       .init(rows: 60, cols: -10))
    }

    // MARK: the service

    /// Hands out one more frame at each listing. A frame's URL is its index.
    private actor Script: MRMSFetching {
        let frames: [MRMSFrame], data: [Data]
        private var listed = 0
        init(_ frames: [MRMSFrame], _ data: [Data]) { self.frames = frames; self.data = data }
        func latestFrames(product: String) async throws -> [MRMSFrame] {
            guard listed < frames.count else { throw URLError(.timedOut) }
            defer { listed += 1 }
            return [frames[listed]]
        }
        func frame(_ f: MRMSFrame) async throws -> Data {
            guard let i = frames.firstIndex(of: f) else { throw URLError(.fileDoesNotExist) }
            return data[i]
        }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [[ConvectiveCell]] = []
        func add(_ c: [ConvectiveCell]) { lock.lock(); all.append(c); lock.unlock() }
        var value: [[ConvectiveCell]] { lock.lock(); defer { lock.unlock() }; return all }
    }

    /// An echo-top frame on a 0.05° grid, 30–40° N and 100–90° W, with one storm `east` cells along.
    private func frame(east: Int) -> Data {
        let n = 201
        let rows = (0..<n).map { j in
            (0..<n).map { i -> UInt16 in (96..<106).contains(j) && ((95 + east)..<(105 + east)).contains(i) ? 15_000 : 2_000 }
        }
        let png = PNGFixture.grey(rows: rows, bitDepth: 16, filters: [UInt8](repeating: 0, count: n))
        return GribFixture.message(ni: n, nj: n, la1: 40, lo1: 260, dLat: 0.05, dLon: 0.05, scanMode: 0, payload: png)
    }

    /// Fly east, 20 NM a frame, past the frames given as (minutes ago, storm's place). The storm's motion in each.
    private func fly(_ frames: [(ago: Double, east: Int)]) async -> [Double?] {
        let start = Date()
        let list = frames.map { MRMSFrame(url: URL(fileURLWithPath: "/\($0.ago)"), at: start.addingTimeInterval(-$0.ago * 60), bytes: 1) }
        var cfg = MRMSEchoTopService.Config()
        cfg.refreshInterval = 0.5
        cfg.maxFrameAge = 7_200
        cfg.fetcher = Script(list, frames.map { frame(east: $0.east) })
        let log = Log()
        let service = MRMSEchoTopService(config: cfg, onUpdate: { c, _ in log.add(c) })
        await service.setCenter(Coord(lat: 35, lon: -95.5))
        await service.sync(enabled: true)
        for k in 1..<frames.count {
            await waitUntil("frame \(k)") { log.value.count >= k }
            await service.setCenter(Coord(lat: 35, lon: -95.5 + Double(k) * 0.4))
        }
        await waitUntil("the last frame", timeout: 20) { log.value.count >= frames.count }
        await service.sync(enabled: false)
        return log.value.map { $0.first?.movingFromDeg }
    }

    func testAStormIsTrackedFromAMovingAircraft() async throws {
        let seen = await fly([(12, 0), (2, 2)])                  // 2 cells, about 5 NM, in ten minutes
        XCTAssertEqual(seen.count, 2)
        XCTAssertNil(try XCTUnwrap(seen.first), "one frame has no motion")
        XCTAssertEqual(try XCTUnwrap(seen.last ?? nil), 270, accuracy: 1)
    }

    /// Measured 50 minutes ago, then a gap in the feed. The old vector is not used on the new storms.
    func testAnOldVectorIsNotUsed() async {
        let seen = await fly([(60, 0), (50, 2), (45, 2), (10, 0), (6, 0)])
        XCTAssertEqual(seen.count, 5)
        XCTAssertEqual(seen.map { $0 == nil }, [true, false, false, true, true])
    }
}
