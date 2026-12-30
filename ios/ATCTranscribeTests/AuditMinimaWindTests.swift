import XCTest
@testable import ATCTranscribe

/// The landable-ground panel plans with the wind on the way down, not the level the map's slider is set to.
@MainActor
final class AuditMinimaWindTests: XCTestCase {

    private struct Fixed: WindGribFetching {
        let payload: Data
        func fetch(_ url: URL) async throws -> Data { payload }
    }
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock(); private var t = Date(timeIntervalSince1970: 1_785_337_200)   // the fixture's valid time
        var now: Date { lock.withLock { t } }
        func add(_ s: TimeInterval) { lock.withLock { t += s } }
    }

    func testTheGlidePlanUsesTheDescentWindAndDropsAnOldRun() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "wind_fixture", withExtension: "grib2"))
        let clock = Clock()
        let winds = WindAloftService(fetcher: Fixed(payload: try Data(contentsOf: url)), now: { clock.now }, cacheDirectory: dir)
        winds.setEnabled(true)
        for _ in 0..<80 where winds.fieldSet == nil { try await Task.sleep(nanoseconds: 50_000_000) }   // bounded: 4 s
        let here = Coord(lat: 32.9, lon: -97)
        let set = try XCTUnwrap(winds.fieldSet)
        let ground = TerrainElevation.shared.sampleElevationFt(at: here) ?? 0
        let expected = try XCTUnwrap(set.descentMeanWind(at: here.lat, lon: here.lon, fromFtMSL: 6_000, groundFt: ground))
        let used = try XCTUnwrap(LandableGroundPanelView.descentWind(winds, at: here, altitudeFtMSL: 6_000))
        XCTAssertEqual(used.fromDeg, expected.fromDeg, accuracy: 0.01)
        XCTAssertEqual(used.kts, expected.kts, accuracy: 0.01)
        clock.add(3 * 86_400)
        XCTAssertNil(LandableGroundPanelView.descentWind(winds, at: here, altitudeFtMSL: 6_000), "a three-day-old run is no wind")
    }
}
