import Combine
import XCTest
@testable import ATCTranscribe

/// An observation that is no longer current must not color a map symbol, fill a chip or pass a temperature
/// limit. Audit hazards-12, and the corrupt values of parse-9.
@MainActor
final class AuditHazardsMetarTests: XCTestCase {

    private func metar(_ fields: String) throws -> Metar {
        try JSONDecoder().decode(Metar.self, from: Data(#"{"icaoId":"KAAA","fltCat":"VFR",\#(fields)}"#.utf8))
    }

    func testAnOldReportIsNotCurrent() throws {
        let epoch = 1_800_000_000
        let m = try metar(#""obsTime":\#(epoch),"temp":-20"#)
        let at = { (min: Double) in Date(timeIntervalSince1970: Double(epoch) + min * 60) }
        XCTAssertEqual(m.currentCategory(at: at(120)), .vfr)
        XCTAssertEqual(m.currentTempC(at: at(120)), -20)
        XCTAssertEqual(m.currentCategory(at: at(121)), .unknown)
        XCTAssertNil(m.currentTempC(at: at(121)))
        XCTAssertEqual(m.category, .vfr, "still held, for the views that show its age")
        XCTAssertFalse(try metar(#""temp":5"#).isCurrent(at: at(0)), "no time: age unknown")
    }

    func testTheChipShowsTheAgeInsteadOfTheColor() throws {
        let epoch = 1_800_000_000
        let m = try metar(#""obsTime":\#(epoch)"#)
        let fresh = FlightCategoryChip.content(m, now: Date(timeIntervalSince1970: Double(epoch + 600)))
        XCTAssertEqual(fresh.text, "VFR")
        XCTAssertEqual(fresh.color, .vfr)
        let old = FlightCategoryChip.content(m, now: Date(timeIntervalSince1970: Double(epoch + 3 * 3_600)))
        XCTAssertEqual(old.text, "VFR 3h old")
        XCTAssertEqual(old.color, .unknown)
        XCTAssertEqual(FlightCategoryChip.content(nil).text, "—")
    }

    func testWhenTheNextChangeIsDue() throws {
        let epoch = 1_800_000_000.0
        let m = try metar(#""obsTime":\#(Int(epoch))"#)
        func next(_ min: Double) -> Double? {
            MetarStore.nextAgeChange([m], now: Date(timeIntervalSince1970: epoch + min * 60))
                .map { ($0.timeIntervalSince1970 - epoch) / 60 }
        }
        XCTAssertEqual(next(10), 121)
        XCTAssertEqual(next(121), 180)
        XCTAssertEqual(next(200), 240)
        XCTAssertNil(next(25 * 60))
        XCTAssertNil(MetarStore.nextAgeChange([], now: Date()))
    }

    /// Nothing is fetched after the report lapses, yet the views must be told.
    func testTheStoreRepublishesWhenAReportLapses() async throws {
        let epoch = Int(Date().timeIntervalSince1970) - 121 * 60 + 1      // lapses within a second
        let m = try metar(#""obsTime":\#(epoch)"#)
        let store = MetarStore()
        store.fetchSeries = { _ in ["KAAA": [m]] }
        var seen: [Metar.Category] = []
        let sink = store.$metars.sink { if let c = $0["KAAA"]?.currentCategory() { seen.append(c) } }
        store.ensure(["KAAA"])
        await waitUntil("the lapse") { seen.last == .unknown }
        XCTAssertEqual(seen.first, .vfr)
        sink.cancel()
    }

    func testCorruptValuesAreHarmless() throws {
        let m = try metar(#""visib":-1e300,"temp":1e300"#)
        XCTAssertFalse(m.summary.isEmpty)
        XCTAssertNil(m.tempC)
    }
}
