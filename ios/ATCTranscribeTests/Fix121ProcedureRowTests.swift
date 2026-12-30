import XCTest
@testable import ATCTranscribe

/// An accepted SID or STAR loads a row ATC's words identify, or nothing.
@MainActor
final class Fix121ProcedureRowTests: XCTestCase {

    override func tearDown() { FlightPlan.clear(); super.tearDown() }

    private func row(_ id: Int, _ kind: String, _ type: String, _ transition: String) -> CIFPProcedure {
        CIFPProcedure(id: id, airport: "KTST", kind: kind, ident: "TEST1", name: "TEST ONE",
                      runway: "", transition: transition, routeType: type)
    }
    private func choose(_ rows: [CIFPProcedure], _ fix: String?, _ fixes: [Int: [String]] = [:]) -> ProcedureRowChoice {
        ProcedureRowChoice.choose(rows: rows, connectingFix: fix) { fixes[$0.id] ?? [] }
    }

    func testTheCommonRowIsPreferred() {
        let rows = [row(1, "SID", "6", "AAAAA"), row(2, "SID", "5", "ALL"), row(3, "SID", "4", "RW04")]
        XCTAssertEqual(choose(rows, nil), .load(rows[1]))
        XCTAssertEqual(choose(rows, "AAAAA", [1: ["XXXXX", "AAAAA"]]), .load(rows[1]))
    }

    func testASingleRowIsLoadedAndNoRowIsNotPublished() {
        let only = row(1, "SID", "4", "RW04")
        XCTAssertEqual(choose([only], nil), .load(only))
        XCTAssertEqual(choose([], "AAAAA"), .notPublished)
    }

    func testADepartureTakesTheExitTheRouteStartsWith() {
        let rows = [row(1, "SID", "6", "AAAAA"), row(2, "SID", "6", "BBBBB"), row(3, "SID", "4", "RW04")]
        let fixes = [1: ["JOINN", "AAAAA"], 2: ["JOINN", "BBBBB"], 3: ["JOINN"]]
        XCTAssertEqual(choose(rows, "bbbbb", fixes), .load(rows[1]))
        XCTAssertEqual(choose(rows, "CCCCC", fixes), .needsTransition)
        XCTAssertEqual(choose(rows, nil, fixes), .needsTransition)
        XCTAssertEqual(choose(rows, "JOINN", fixes), .needsTransition, "a runway row is not an exit")
    }

    func testAnArrivalTakesTheEntryTheRouteEndsWith() {
        let rows = [row(1, "STAR", "4", "AAAAA"), row(2, "STAR", "4", "BBBBB"), row(3, "STAR", "6", "RW04")]
        let fixes = [1: ["AAAAA", "JOINN"], 2: ["BBBBB", "JOINN"], 3: ["JOINN", "ENDDD"]]
        XCTAssertEqual(choose(rows, "BBBBB", fixes), .load(rows[1]))
        XCTAssertEqual(choose(rows, "JOINN", fixes), .needsTransition)
    }

    // MARK: through the accept button, on the bundled data

    private func accept(_ kind: ATCCommandKind, _ ident: String, at airport: String, route: [String],
                        already: LoadedProcedure? = nil) -> AppModel {
        let m = AppModel()
        m.airport = airport
        var plan = FlightPlan()
        plan.departure = airport; plan.destination = "KDEN"; plan.route = route
        if let already { plan.loadProcedure(already) }
        m.flightPlan = plan
        m.efbSuggestion = EFBSuggestion.make(id: "t", command: ATCCommand(kind: kind, target: ident, qualifier: ""), source: "")
        m.acceptEFBSuggestion()
        return m
    }

    /// Albuquerque's ADYOS3 has two exits and no common row; the first by name is GUP.
    func testAcceptingADepartureUsesTheFiledExit() throws {
        try XCTSkipUnless(CIFP.available, "cifp.sqlite not present")
        let m = accept(.loadSID, "ADYOS3", at: "KABQ", route: ["ZUN"])
        XCTAssertEqual(m.flightPlan?.departureProcedure?.transition, "ZUN")
    }

    func testAcceptingAnUnclearDepartureLoadsNothingAndSaysWhy() throws {
        try XCTSkipUnless(CIFP.available, "cifp.sqlite not present")
        let m = accept(.loadSID, "ADYOS3", at: "KABQ", route: ["CIM"])
        XCTAssertNil(m.flightPlan?.departureProcedure)
        XCTAssertTrue(m.detail.contains("several transitions"), m.detail)
        XCTAssertNil(m.efbSuggestion)
    }

    /// The slot already holds this SID from before, so the slot alone looks like success.
    func testAnEarlierLoadDoesNotHideThatNothingWasLoaded() throws {
        try XCTSkipUnless(CIFP.available, "cifp.sqlite not present")
        let old = LoadedProcedure(airport: "KABQ", kind: "SID", ident: "ADYOS3", name: "ADYOS THREE",
                                  runway: "", transition: "GUP", fixes: [])
        let m = accept(.loadSID, "ADYOS3", at: "KABQ", route: ["CIM"], already: old)
        XCTAssertTrue(m.detail.contains("several transitions"), m.detail)
        XCTAssertEqual(m.flightPlan?.departureProcedure?.transition, "GUP", "and it is left alone")
    }

    func testAnUnpublishedNameStillSaysSo() throws {
        try XCTSkipUnless(CIFP.available, "cifp.sqlite not present")
        let m = accept(.loadStar, "NOSUCH9", at: "KABQ", route: [])
        XCTAssertTrue(m.detail.contains("isn't published"), m.detail)
    }
}
