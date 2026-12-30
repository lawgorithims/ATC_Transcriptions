import SQLite3
import XCTest
@testable import ATCTranscribe

/// A coded arc goes round its centre the way the FAA published it, not the shorter way.
final class Fix121ArcTurnTests: XCTestCase {

    private let centre = Coord(lat: 45.6947, lon: -118.8428)
    private func at(_ bearing: Double, _ nm: Double = 20) -> Coord {
        Geo.point(from: centre, bearingDeg: bearing, distanceNm: nm)
    }
    private func closest(_ pts: [Coord], toBearing b: Double) -> Double {
        pts.map { p -> Double in
            let d = abs(Geo.bearing(centre, p) - b).truncatingRemainder(dividingBy: 360)
            return min(d, 360 - d)
        }.min() ?? 999
    }

    func testThePublishedTurnDecidesTheSide() {
        let left = ProcedureRoute.arcPoints(from: at(100), to: at(240), centre: centre, turn: "L")
        XCTAssertLessThan(closest(left, toBearing: 0), 5, "left from 100 to 240 goes through north")
        XCTAssertGreaterThan(closest(left, toBearing: 170), 60)
        for turn in ["R", "", "r"] {
            let right = ProcedureRoute.arcPoints(from: at(100), to: at(240), centre: centre, turn: turn)
            XCTAssertLessThan(closest(right, toBearing: 170), 5, "turn '\(turn)'")
        }
        for p in left { XCTAssertEqual(Geo.nmBetween(centre, p), 20, accuracy: 0.05) }
        XCTAssertLessThan(left.count, 60)
    }

    func testNearlyAFullCircleIsRefused() {
        XCTAssertTrue(ProcedureRoute.arcPoints(from: at(100), to: at(101), centre: centre, turn: "L").isEmpty)
        XCTAssertFalse(ProcedureRoute.arcPoints(from: at(0), to: at(267.5), centre: centre, turn: "R").isEmpty,
                       "the largest arc in the shipped cycle")
    }

    func testTheVectorChartTurnsTheSameWay() throws {
        var arc = CIFPLeg(seq: 20, fix: "BBBBB", coord: at(240, 5), legType: "RF", course: nil, altitude: "",
                          turnDirection: "L")
        arc.arcCentre = centre
        let legs = [CIFPLeg(seq: 10, fix: "AAAAA", coord: at(100, 5), legType: "IF", course: nil, altitude: ""), arc]
        let chart = VectorProcedureChart.build(legs: legs, airport: "KTST", procedureName: "T", kind: "IAP")
        let track = chart.primitives.compactMap { p -> [Coord]? in if case .track(let t) = p { return t }; return nil }
        XCTAssertLessThan(closest(try XCTUnwrap(track.first), toBearing: 0), 5)
    }

    /// KMSO's RNAV (RNP) Z 12: JUMIS to NABNE is 219 degrees to the RIGHT.
    func testMissoulaTurnsRightOnTheMap() throws {
        try XCTSkipUnless(CIFP.available, "cifp.sqlite not present")
        let row = try XCTUnwrap(CIFP.procedures(airport: "KMSO").first { $0.ident == "H12-Z" && $0.transition == "LOLLO" })
        let arc = try XCTUnwrap(CIFP.legs(procedureID: row.id).first { $0.fix == "NABNE" })
        let c = try XCTUnwrap(arc.arcCentre)
        var plan = FlightPlan()
        plan.approachProcedure = LoadedProcedure(airport: "KMSO", kind: "IAP", ident: row.ident, name: row.name,
                                                 runway: row.runway, transition: row.transition, fixes: [])
        let path = ProcedureRoute.resolve(plan)
        let end = try XCTUnwrap(path.firstIndex { $0.ident == "NABNE" })
        let start = try XCTUnwrap(path[..<end].lastIndex { $0.ident == "JUMIS" })
        XCTAssertGreaterThan(end - start, 40, "219 degrees, one point per 4")
        let a = Geo.bearing(c, path[start].coord), b = Geo.bearing(c, path[start + 1].coord)
        let step = (b - a + 540).truncatingRemainder(dividingBy: 360) - 180
        XCTAssertGreaterThan(step, 0, "to the right of the centre bearing")
    }

    // MARK: every arc in the bundled cycle

    private struct Row { let proc: Int64; let coord: Coord?; let type: String; let turn: String; let navaid: String; let rf: Coord? }

    private func rows() throws -> [Row] {
        let url = try XCTUnwrap(NavDataUpdate.activeURL(.cifp))
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        let sql = """
            SELECT procedure_id, lat, lon, leg_type, COALESCE(turn,''), COALESCE(recd_navaid,''), rf_lat, rf_lon
            FROM leg ORDER BY procedure_id, seq
            """
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &st, nil), SQLITE_OK)
        func text(_ c: Int32) -> String { sqlite3_column_text(st, c).map { String(cString: $0) } ?? "" }
        func coord(_ c: Int32) -> Coord? {
            guard sqlite3_column_type(st, c) != SQLITE_NULL else { return nil }
            return Coord(lat: sqlite3_column_double(st, c), lon: sqlite3_column_double(st, c + 1))
        }
        var out: [Row] = []
        while sqlite3_step(st) == SQLITE_ROW {
            out.append(Row(proc: sqlite3_column_int64(st, 0), coord: coord(1), type: text(3), turn: text(4),
                           navaid: text(5), rf: coord(6)))
        }
        return out
    }

    /// Arcs drawn, and those drawn against their published turn, with and without the turn passed in.
    func testNoArcInTheCycleIsDrawnAgainstItsPublishedTurn() throws {
        try XCTSkipUnless(CIFP.available, "cifp.sqlite not present")
        let all = try rows()
        var drawn = 0, wrong = 0, wrongShortWay = 0
        func against(_ pts: [Coord], _ from: Coord, _ c: Coord, _ turn: String) -> Bool {
            guard let p = pts.first else { return false }
            let step = (Geo.bearing(c, p) - Geo.bearing(c, from) + 540).truncatingRemainder(dividingBy: 360) - 180
            return turn == "R" ? step < 0 : step > 0
        }
        for (a, b) in zip(all, all.dropFirst()) where a.proc == b.proc && (b.type == "RF" || b.type == "AF") {
            guard let from = a.coord, let to = b.coord, ["L", "R"].contains(b.turn),
                  let c = b.type == "RF" ? b.rf : NavDatabase.resolve(b.navaid, near: to) else { continue }
            let short = ProcedureRoute.arcPoints(from: from, to: to, centre: c)
            let now = ProcedureRoute.arcPoints(from: from, to: to, centre: c, turn: b.turn)
            XCTAssertEqual(short.isEmpty, now.isEmpty, "the turn must not lose an arc")
            if !now.isEmpty { drawn += 1 }
            if against(short, from, c, b.turn) { wrongShortWay += 1 }
            if against(now, from, c, b.turn) { wrong += 1 }
        }
        print("ARCS drawn \(drawn), against the turn: before \(wrongShortWay), after \(wrong)")
        XCTAssertGreaterThan(drawn, 2000)
        XCTAssertGreaterThan(wrongShortWay, 50, "the shorter way is wrong often enough to matter")
        XCTAssertEqual(wrong, 0)
    }
}
