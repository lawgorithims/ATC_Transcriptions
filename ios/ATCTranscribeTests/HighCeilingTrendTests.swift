import XCTest
@testable import ATCTranscribe

/// A layer above 12,000 ft counts as no ceiling, so it clearing away is not a fall.
final class HighCeilingTrendTests: XCTestCase {

    private func trend(_ ceilings: [Int?]) throws -> MetarTrend.Result {
        let obs = try ceilings.enumerated().map { k, c in
            let clouds = c.map { #"[{"cover":"BKN","base":\#($0)}]"# } ?? "[]"
            let json = #"{"icaoId":"KBOS","obsTime":\#(1_800_000_000 + k * 3_600),"visib":10,"clouds":\#(clouds)}"#
            return try JSONDecoder().decode(Metar.self, from: Data(json.utf8))
        }
        return try XCTUnwrap(MetarTrend.analyze(ident: "KBOS", observations: obs))
    }

    func testAHighLayerClearingIsNotDeterioration() throws {
        let t = try trend([25_000, 25_000, nil])
        XCTAssertEqual(try XCTUnwrap(t.ceilingRateFtPerHr), 0, accuracy: 0.001)
        XCTAssertEqual(t.direction, .steady)
        XCTAssertFalse(t.isSignificant)
        XCTAssertFalse(t.projectsCategoryDrop)
    }

    func testAHighLayerComingDownStillIs() throws {
        let t = try trend([25_000, 6_000, 3_000])
        XCTAssertEqual(t.direction, .deteriorating)
        XCTAssertTrue(t.isSignificant)
    }

    /// The rate is printed as a whole number, which crashes on one too large to be whole.
    func testADamagedCeilingDoesNotCrashTheSummary() throws {
        for bad in [Int.min + 1, Int.max] { XCTAssertFalse(try trend([bad, 5_000, 4_000]).summary.isEmpty) }
    }
}
