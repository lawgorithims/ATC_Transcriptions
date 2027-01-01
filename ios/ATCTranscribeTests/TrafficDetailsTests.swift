import XCTest
@testable import ATCTranscribe

/// The card a tap on live traffic opens: which rows it has and what they say.
final class TrafficDetailsTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_782_650_000)

    private func internet(_ fields: String) throws -> Aircraft {
        let json = "{\"now\": 1782650000000, \"ac\": [{\"hex\": \"a0f1c2\", \(fields)}]}"
        return try XCTUnwrap(Aircraft.decode(Data(json.utf8), fetchedAt: now).aircraft.first)
    }

    private func rows(_ ac: Aircraft, own: OwnAltitudes = OwnAltitudes()) -> [String: String] {
        let all = TrafficDetails.rows(for: ac, own: own, now: now)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "a repeated label breaks the list")
        return Dictionary(all.map { ($0.label, $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    func testAFullContactShowsWhoItIsAndWhatItIsDoing() throws {
        let ac = try internet("""
        "flight": "N172SP  ", "r": "N172SP", "t": "C172", "category": "A1", "lat": 32.9, "lon": -97.0, "alt_baro": 4500,
        "alt_geom": 4700, "baro_rate": -640, "gs": 104.6, "track": 7.2, "squawk": "1200", "seen": 4.0, "seen_pos": 4.0
        """)
        XCTAssertEqual(TrafficDetails.rows(for: ac, own: OwnAltitudes(ellipsoidFt: 4_200), now: now).map { "\($0.label): \($0.value)" }, [
            "Registration: N172SP", "Type: Cessna 172 Skyhawk (C172)", "Category: Light, under 15,500 lb",
            "Pressure altitude: 4,500 ft", "Compared with you: 500 ft above", "Vertical speed: Descending 600 ft/min",
            "Ground speed: 105 kt", "Track: 007°T", "Squawk: 1200", "ICAO address: A0F1C2", "Last heard: 4 s ago",
        ])
    }

    func testAContactThatSaysLittleStillSaysWhatIsMissing() throws {
        let r = rows(try internet("\"seen\": 130"))
        XCTAssertEqual(r["Registration"], "Not known")
        XCTAssertEqual(r["Type"], "Not known")
        XCTAssertEqual(r["Altitude"], "Not known")
        XCTAssertEqual(r["Last heard"], "2 min ago")
        for absent in ["Category", "Compared with you", "Vertical speed", "Ground speed", "Track", "Squawk"] {
            XCTAssertNil(r[absent], absent)
        }
    }

    func testAnAircraftOnTheGroundHasNoClimbAndNoComparison() throws {
        let r = rows(try internet("\"alt_baro\": \"ground\", \"alt_geom\": 600, \"baro_rate\": 64"), own: OwnAltitudes(ellipsoidFt: 4_200))
        XCTAssertEqual(r["Altitude"], "On the ground")
        XCTAssertNil(r["Compared with you"])
        XCTAssertNil(r["Vertical speed"])
    }

    func testAGPSAltitudeIsNotCalledAPressureAltitude() throws {
        let r = rows(try internet("\"alt_geom\": 4700"))
        XCTAssertEqual(r["GPS altitude"], "4,700 ft")
        XCTAssertNil(r["Pressure altitude"])
    }

    func testVerticalSpeedInWords() {
        XCTAssertEqual(TrafficDetails.verticalText(1_216), "Climbing 1,200 ft/min")
        XCTAssertEqual(TrafficDetails.verticalText(-64), "Descending 100 ft/min")
        XCTAssertEqual(TrafficDetails.verticalText(-49), "Level")
        XCTAssertEqual(TrafficDetails.verticalText(0), "Level")
    }

    /// The new fields are extras. A strange value in one may cost that field, never the traffic picture.
    func testAnOddValueInANewFieldCostsOnlyThatField() throws {
        let ac = try internet("\"alt_baro\": 4500, \"alt_geom\": \"high\", \"baro_rate\": {}, \"geom_rate\": 320, \"category\": 7")
        XCTAssertEqual(ac.altBaroFt, 4_500)
        XCTAssertNil(ac.altGeomFt)
        XCTAssertEqual(ac.verticalRateFpm, 320)
        XCTAssertNil(ac.category)
        XCTAssertNil(try internet("\"alt_geom\": 1e300, \"baro_rate\": -1e300").altGeomFt)
        XCTAssertNil(try internet("\"alt_geom\": null, \"category\": null").category)
    }

    func testAStratuxContactCarriesItsSquawkCategoryAndClimb() throws {
        let json = "{\"Icao_addr\": 10547612, \"Reg\": \"N172SP\", \"Alt\": 4500, \"Vvel\": 700, \"Speed_valid\": true, \"Squawk\": 363, \"Emitter_category\": 9}"
        let ac = try XCTUnwrap(JSONDecoder().decode(StratuxTraffic.self, from: Data(json.utf8)).aircraft(receivedAt: now))
        let r = rows(ac)
        XCTAssertEqual(r["Registration"], "N172SP")
        XCTAssertEqual(r["Type"], "Not known", "a Stratux is not told the type")
        XCTAssertEqual(r["Squawk"], "0363")
        XCTAssertEqual(r["Category"], "Glider")
        XCTAssertEqual(r["Vertical speed"], "Climbing 700 ft/min")
    }

    func testAStratuxNumberThatIsNotASquawkOrACategoryIsLeftOut() throws {
        for (squawk, category) in [(0, 0), (1289, 8), (99999, 99), (-1, -1)] {
            let json = "{\"Icao_addr\": 10547612, \"Squawk\": \(squawk), \"Emitter_category\": \(category)}"
            let ac = try XCTUnwrap(JSONDecoder().decode(StratuxTraffic.self, from: Data(json.utf8)).aircraft(receivedAt: now))
            XCTAssertNil(ac.squawk, "\(squawk)")
            XCTAssertNil(ac.category, "\(category)")
        }
    }

    private func stratux(_ fields: String) throws -> Aircraft {
        try XCTUnwrap(JSONDecoder().decode(StratuxTraffic.self, from: Data("{\"Icao_addr\": 10547612, \(fields)}".utf8)).aircraft(receivedAt: now))
    }

    /// 0 is what a Stratux sends before it is told a climb rate. "Level" would be a statement the aircraft never made.
    func testAClimbRateThatWasNeverSentIsNotCalledLevel() throws {
        XCTAssertNil(rows(try stratux("\"Alt\": 4500, \"Vvel\": 0, \"Speed_valid\": true"))["Vertical speed"])
        XCTAssertNil(rows(try stratux("\"Alt\": 4500, \"Vvel\": 700, \"Speed_valid\": false"))["Vertical speed"])
        XCTAssertEqual(rows(try internet("\"alt_baro\": 4500, \"baro_rate\": 0"))["Vertical speed"], "Level")
    }

    /// The registration a Stratux works out from a made-up address is some other aircraft's.
    func testATemporaryAddressNamesNoAircraft() throws {
        for type in [1, 3, 4, 5] {
            for tail in ["N172SP", "ut72SP"] {
                let ac = try stratux("\"Reg\": \"N172SP\", \"Tail\": \"\(tail)\", \"Addr_type\": \(type)")
                XCTAssertNil(ac.label)
                XCTAssertNil(rows(ac)["ICAO address"])
                XCTAssertNil(TrafficDetails.faaRegistryURL(ac.registration))
            }
        }
        XCTAssertEqual(try stratux("\"Reg\": \"N172SP\", \"Tail\": \"VFR\", \"Addr_type\": 1").callsign, "VFR")
        for type in [0, 2, 6] { XCTAssertEqual(try stratux("\"Reg\": \"N172SP\", \"Addr_type\": \(type)").registration, "N172SP") }
        let json = "{\"now\": 1782650000000, \"ac\": [{\"hex\": \"~2b3c4d\", \"seen\": 1}]}"
        XCTAssertNil(rows(try XCTUnwrap(Aircraft.decode(Data(json.utf8), fetchedAt: now).aircraft.first))["ICAO address"])
    }

    /// The online feed empties its list for a few seconds each time it re-centers on you.
    func testAShortGapIsNotCalledGone() throws {
        let ac = try internet("\"seen\": 4.0, \"seen_pos\": 4.0")
        XCTAssertFalse(TrafficDetails.isGone(ac, now: now.addingTimeInterval(10)))
        XCTAssertTrue(TrafficDetails.isGone(ac, now: now.addingTimeInterval(27)))
    }

    // MARK: type names

    func testATypeWithNoNameShowsItsCode() {
        XCTAssertEqual(TrafficDetails.typeText("b738"), "Boeing 737-800 (B738)")
        XCTAssertEqual(TrafficDetails.typeText("ZZZZ"), "ZZZZ")
        XCTAssertNil(TrafficDetails.typeText("  "))
        XCTAssertNil(TrafficDetails.typeText(nil))
    }

    /// Also proves the table loads: a code written twice in it stops the app the first time it is used.
    func testEveryTypeCodeIsWellFormed() {
        XCTAssertGreaterThan(AircraftTypeNames.table.count, 200)
        for (code, name) in AircraftTypeNames.table {
            XCTAssertNotNil(code.range(of: "^[A-Z][A-Z0-9]{1,3}$", options: .regularExpression), code)
            XCTAssertFalse(name.isEmpty, code)
        }
    }

    // MARK: the FAA record

    func testOnlyAUSRegistrationOpensTheFAARecord() {
        for good in ["N1", "N172SP", "N12345", "N1234Z", "N10WN", "N9AB", "n172sp"] {
            XCTAssertEqual(TrafficDetails.faaRegistryURL(good)?.query, "nNumberTxt=\(good.uppercased())", good)
        }
        for bad in [nil, "", "N", "N0123", "N123456", "N12I", "N12O", "NABC", "N1234AB", "C-GABC", "G-ABCD", "N12-3", "N1&x=2", "N1\n"] {
            XCTAssertNil(TrafficDetails.faaRegistryURL(bad), bad ?? "nil")
        }
    }
}
