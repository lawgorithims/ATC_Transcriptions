import XCTest
@testable import ATCTranscribe

/// The Flight Bag data layer: chart-cycle validity (expiry) + region bundles, from the bundled
/// `procedures.json`. Skips gracefully if the resource isn't in the test host.
final class FlightBagTests: XCTestCase {

    func testCycleExpiryLogic() throws {
        let exp = try XCTUnwrap(Procedures.expiryDate, "bundled cycle has an expiry date")
        // A day before expiry is current; a day after is expired.
        XCTAssertFalse(Procedures.isExpired(asOf: exp.addingTimeInterval(-86_400)))
        XCTAssertTrue(Procedures.isExpired(asOf: exp.addingTimeInterval(86_400)))
        // Exactly-at-expiry counts as expired (>=).
        XCTAssertTrue(Procedures.isExpired(asOf: exp))
        // daysUntilExpiry counts down.
        XCTAssertEqual(Procedures.daysUntilExpiry(asOf: exp.addingTimeInterval(-3 * 86_400)), 3)
        XCTAssertEqual(Procedures.daysUntilExpiry(asOf: exp.addingTimeInterval(-86_400)), 1)
    }

    func testCycleWindowOrdered() throws {
        let eff = try XCTUnwrap(Procedures.effectiveDate)
        let exp = try XCTUnwrap(Procedures.expiryDate)
        XCTAssertLessThan(eff, exp, "effective date precedes expiry")
        // FAA d-TPP cycles are 28 days.
        //
        // Counted in UTC, NOT `Calendar.current` — the same rule `Procedures.daysUntilExpiry`
        // states for itself ("counted in UTC so it doesn't drift with the device timezone"),
        // because both dates are 0901Z instants.
        //
        // This is not pedantry. Measured with a local calendar, any cycle that straddles a DST
        // transition comes up a day short: cycle 2611 runs 2026-10-29 to 2026-11-26, US DST ends
        // on 2026-11-01, and in America/Denver those two instants are 27 days 23 hours apart —
        // so this assertion failed on correct data, for a reason that had nothing to do with the
        // FAA. It would have recurred every autumn.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let days = utc.dateComponents([.day], from: eff, to: exp).day ?? 0
        XCTAssertEqual(days, 28, "a d-TPP cycle is 28 days")
    }

    func testRegionsCoverAirportsWithPlates() throws {
        try XCTSkipIf(Procedures.regionNames.isEmpty, "no region bundles in the test host")
        // A well-known airport lands in the expected region.
        XCTAssertTrue(Procedures.airports(inRegion: "Northeast").contains("KBOS"))
        XCTAssertTrue(Procedures.airports(inRegion: "Southwest").contains("KLAX"))
        // Every airport listed in a region actually publishes plates (sampled).
        for r in Procedures.regionNames {
            for icao in Procedures.airports(inRegion: r).prefix(10) {
                XCTAssertFalse(Procedures.forAirport(icao).isEmpty, "\(icao) in \(r) has no plates")
            }
        }
    }

    @MainActor
    func testRouteAirportsDedupesAndKeepsOnlyPlateAirports() {
        // nil plan → empty; the helper only keeps idents that publish plates.
        XCTAssertTrue(PlateBag.routeAirports(nil).isEmpty)
        // A stopover with a digit in its name is packed too; an airway or a fix is not.
        let plan = FlightPlan(route: ["00R", "V16", "GOPHR"])
        XCTAssertEqual(PlateBag.routeAirports(plan), ["00R"])
    }

    // MARK: Phase 3 — plate priming

    func testPlateIndexPrimingForRoute() throws {
        try XCTSkipIf(PlateIndex.count == 0, "no plate index bundled in the test host")
        let e = try XCTUnwrap(PlateIndex.lookup("KBOS"))
        XCTAssertFalse(e.freqs.isEmpty, "KBOS charts carry frequencies")
        XCTAssertFalse(e.fixes.isEmpty, "KBOS charts carry fixes")

        let p = PlateIndex.priming(for: ["KBOS", "KLAX"])
        XCTAssertTrue(p.promptLine.hasPrefix("Chart fixes:"), "decode-bias line built")
        XCTAssertTrue(p.block.contains("KBOS"), "LLM block names the route airport")
        // Decode-bias line is capped to 12 fixes (P1 — parity with the vicinity line, protects the budget).
        let fixCount = p.promptLine.dropFirst("Chart fixes: ".count).split(separator: ",").count
        XCTAssertLessThanOrEqual(fixCount, 12, "decode-bias fixes are capped")

        // No route / unknown airport → empty priming (clears the channel).
        XCTAssertTrue(PlateIndex.priming(for: []).block.isEmpty)
        XCTAssertTrue(PlateIndex.priming(for: ["ZZZZ"]).block.isEmpty)
    }
}
