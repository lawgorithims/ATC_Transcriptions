import XCTest
@testable import ATCTranscribe

/// Airports outside the K codes: the FAA identifier is read from the airport table, never cut out of the
/// ICAO one, and a field that is not found in its booklet is not "standard minimums apply".
final class Fix121AlternateMinimaTests: XCTestCase {

    /// The shape of the Alaska booklet: the field, and the next one after it.
    private let alaska = """
    ANCHORAGE, AK
    TED STEVENS ANCHORAGE
    INTL (ANC).………..………….ILS or LOC Rwy 7R1
    RNAV (GPS) Rwy 7L1
    1NA when local weather not available.
    BETHEL, AK
    BETHEL (BET).………..………….ILS or LOC Rwy 19R2
    2Cat D 900-2¾.
    """

    func testAnchorageIsFoundInItsBooklet() throws {
        try XCTSkipUnless(AirportData.isQueryable, "apt.sqlite not present")
        let m = try XCTUnwrap(AlternateMinimaParser.parse(text: alaska, ident: "PANC", publishedRunways: ["07L", "07R"]))
        XCTAssertEqual(m.entries.count, 2, "its own two, and none of Bethel's")
        XCTAssertEqual(m.footnotes[1], "NA when local weather not available.")
        let bethel = try XCTUnwrap(AlternateMinimaParser.parse(text: alaska, ident: "PABE", publishedRunways: ["19R"]))
        XCTAssertEqual(bethel.entries.count, 1)
    }

    func testAFieldThatIsReallyAbsentIsStillNotFound() {
        XCTAssertNil(AlternateMinimaParser.parse(text: alaska, ident: "PHNL", publishedRunways: ["08L"]))
        XCTAssertNil(AlternateMinimaParser.parse(text: alaska, ident: "KBOS", publishedRunways: ["04L"]))
    }

    @MainActor func testNotFoundIsNeverCalledStandard() {
        let s = AlternateMinimaStore.unmatchedNote.lowercased()
        XCTAssertFalse(s.contains("standard"))
        XCTAssertTrue(s.contains("could not be matched"))
    }

    func testTheOtherIdentifierComesFromTheTable() throws {
        try XCTSkipUnless(AirportData.isQueryable, "apt.sqlite not present")
        for (icao, faa) in [("PANC", "ANC"), ("PHNL", "HNL"), ("TJSJ", "SJU"), ("PABE", "BET"), ("PGUM", "GUM"),
                            ("NSTU", "PPG")] {
            XCTAssertEqual(AirportKey.forms(icao).alternate, faa)
            XCTAssertEqual(AirportKey.forms(faa).alternate, icao, "and back")
            XCTAssertTrue(FlightPlan.sameAirport(icao, faa), "or a retyped endpoint drops the loaded procedure")
        }
        XCTAssertEqual(AirportKey.forms("PZZZ").alternate, "PZZZ", "an unknown code has no other form to guess")
        XCTAssertFalse(FlightPlan.sameAirport("PANC", "PABE"))
    }

    /// Every field that has the booklet, in the whole index.
    @MainActor func testEveryBookletFieldHasItsFAACode() throws {
        try XCTSkipUnless(AirportData.isQueryable && Procedures.airportCount > 0, "bundled data not present")
        var checked = 0
        for region in Procedures.regionNames {
            for ident in Procedures.airports(inRegion: region) where !ident.hasPrefix("K") && ident.count == 4 {
                guard AlternateMinimaStore.booklet(for: ident) != nil,
                      let faa = AirportData.airport(ident)?.ident else { continue }
                let f = AirportKey.forms(ident)
                XCTAssertTrue(f.asGiven == faa || f.alternate == faa, "\(ident) is \(faa), got \(f.alternate)")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 100)
    }

    func testAnAlaskaFieldIsReachedByItsFAACode() throws {
        try XCTSkipUnless(CIFP.available && Procedures.airportCount > 0, "bundled data not present")
        XCTAssertFalse(Procedures.forAirport("ANC").isEmpty)
        XCTAssertFalse(CIFP.runways(airport: "ANC").isEmpty)
        XCTAssertTrue(Procedures.hasAirport("ANC"))
    }
}
