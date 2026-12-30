import XCTest
@testable import ATCTranscribe

/// Typing a route must not cost the pilot the approach that is loaded, and a route may end at "00R".
final class AuditMinimaRouteTests: XCTestCase {

    private func plan(_ dep: String, _ route: [String], _ dest: String, approachAt: String) -> FlightPlan {
        var p = FlightPlan()
        p.departure = dep; p.route = route; p.destination = dest
        p.approachProcedure = LoadedProcedure(airport: approachAt, kind: "IAP", ident: "I05", name: "ILS RWY 5",
                                              runway: "RW05", transition: "", fixes: [])
        return p
    }

    // MARK: a pause while typing

    func testAPauseWithTheDestinationHalfTypedDoesNotCommit() {
        let p = plan("KBOS", ["BOSOX"], "KPVD", approachAt: "KPVD")
        for typed in ["KBOS BOSOX ", "KBOS BOSOX KPV", "KBOS BOSOX PVD KBOS", ""] {
            XCTAssertTrue(FlightPlanBar.pauseWouldDropProcedure(typed, plan: p), typed)
        }
        XCTAssertFalse(FlightPlanBar.pauseWouldDropProcedure("KBOS BOSOX PVD KPVD", plan: p))
    }

    func testAPauseCommitsAsBeforeWhenNoProcedureIsAtStake() {
        var p = plan("KBOS", ["BOSOX"], "KPVD", approachAt: "KPVD")
        p.approachProcedure = nil
        XCTAssertFalse(FlightPlanBar.pauseWouldDropProcedure("KBOS BOSOX ", plan: p))
        XCTAssertFalse(FlightPlanBar.pauseWouldDropProcedure("KBOS", plan: nil))
    }

    func testWhatIsDroppedIsNamed() {
        let p = plan("KBOS", [], "KPVD", approachAt: "KPVD")
        XCTAssertEqual(p.proceduresDropped(ifDeparture: "KBOS", destination: "KORD"), ["Approach · ILS RWY 5"])
        XCTAssertEqual(p.proceduresDropped(ifDeparture: "KORD", destination: "KPVD"), [])
    }

    func testAnAltitudeChangeIsNotARouteChange() {
        let a = plan("KBOS", ["BOSOX"], "KPVD", approachAt: "KPVD")
        var b = a; b.cruiseAltitudeFt = 7_000
        XCTAssertTrue(FlightPlanBar.sameRoute(a, b))
        b.route = []
        XCTAssertFalse(FlightPlanBar.sameRoute(a, b))
    }

    // MARK: identifiers with a digit

    func testARouteMayEndAtAnAirportWithADigit() {
        for id in ["00R", "K00R", "02A"] {
            let r = FlightPlan.parseRoute("KIAH \(id)")
            XCTAssertEqual(r.departure, "KIAH"); XCTAssertEqual(r.destination, id); XCTAssertEqual(r.route, [])
        }
        XCTAssertEqual(FlightPlan.parseRoute("00R KIAH").departure, "00R")
    }

    func testAirwaysAndProcedureNamesAreStillNotAirports() {
        XCTAssertNil(FlightPlan.parseRoute("KBOS V16").destination)
        XCTAssertNil(FlightPlan.parseRoute("KBOS Q105").destination)
        XCTAssertNil(FlightPlan.parseRoute("KBOS GOPHR1").destination)
        XCTAssertNil(FlightPlan.parseRoute("KBOS PVD").destination, "a three-letter token is a navaid")
    }

    func testTheEndpointThePlanAlreadyHasIsKept() {
        var p = FlightPlan(); p.departure = "KBOS"; p.destination = "PVD"
        XCTAssertEqual(FlightPlan.parseRoute("KBOS BOSOX PVD", current: p).destination, "PVD")
    }

    func testEditingARouteToSuchAnAirportKeepsItsApproach() {
        for typed in ["00R", "K00R"] {
            let p = plan("KIAH", [], "00R", approachAt: "00R")
            let r = FlightPlan.parseRoute("KIAH IDU \(typed)", current: p)
            XCTAssertEqual(p.proceduresDropped(ifDeparture: r.departure ?? "", destination: r.destination ?? ""), [], typed)
        }
        XCTAssertFalse(FlightPlan.sameAirport("00R", "02A"))
        XCTAssertFalse(FlightPlan.sameAirport("KBOS", "KPVD"))
    }
}
