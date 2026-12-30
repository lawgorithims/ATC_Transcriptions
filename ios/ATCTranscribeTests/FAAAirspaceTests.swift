import XCTest
@testable import ATCTranscribe

/// The on-device airspace build, on made-up service replies. Parity with the project's scripts was measured on
/// the real cycle 2613: the same 2,835 areas, names, floors and ceilings, outlines within 173 m.
final class FAAAirspaceTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private let day24 = ISO8601DateFormatter().date(from: "2026-12-23T12:04:33Z")!       // a real load time

    private func feature(_ id: Int, _ a: [String: Any], ring: [[Double]]? = nil) -> [String: Any] {
        let x = -100 + Double(id % 50) * 0.1, y = 35 + Double(id / 50) * 0.1
        return ["attributes": a.merging(["OBJECTID": id]) { $1 },
                "geometry": ["rings": [ring ?? [[x, y], [x + 0.05, y], [x + 0.05, y + 0.05], [x, y + 0.05], [x, y]]]]]
    }
    /// Fourteen replies in the order `sources` asks for them: class 0-3, special use 4-6, defense 7, counts 8-10, layers 11-13.
    private func replies(classRows: Int = 1_100, edited: Date? = nil) -> [[String: Any]] {
        let cls = (0..<classRows).map { i in
            feature(i, ["CLASS": ["B", "C", "D"][i % 3], "NAME": "AREA \(i)", "LOWER_VAL": 0, "UPPER_VAL": 2_800])
        }
        let sua = (0..<1_300).map { i in
            feature(i, ["TYPE_CODE": ["MOA", "R", "W", "A", "MOA", "R", "P"][i % 7], "NAME": "S-\(i)", "LOWER_VAL": "180", "LOWER_UOM": "FL",
                        "LOWER_CODE": "STD", "UPPER_VAL": "-9998", "UPPER_UOM": NSNull(), "UPPER_CODE": "UNLTD"])
        }
        func pages(_ r: [[String: Any]], _ size: Int, _ n: Int) -> [[String: Any]] {
            (0..<n).map { p in
                let part = Array(r.dropFirst(p * size).prefix(size))
                return r.count > (p + 1) * size ? ["features": part, "exceededTransferLimit": true] : ["features": part]
            }
        }
        return pages(cls, 500, 4) + pages(sua, 1_000, 3) + [["features": [feature(1, ["NAME": "BASE TFR"])]]]
            + [["count": classRows], ["count": 1_300], ["count": 1]]
            + (0..<3).map { _ in ["editingInfo": ["dataLastEditDate": (edited ?? day24).timeIntervalSince1970 * 1_000]] }
    }
    private func build(_ r: [[String: Any]]) throws -> (eff: String, url: URL) {
        let files = try r.enumerated().map { i, o -> URL in
            let u = dir.appendingPathComponent("r\(i)"); try JSONSerialization.data(withJSONObject: o).write(to: u); return u
        }
        let out = dir.appendingPathComponent("out.json")
        return (try FAAAirspace.build(files, to: out), out)
    }

    func testBuildsADatedLayerTheInstallerAccepts() throws {
        let (eff, url) = try build(replies())
        XCTAssertEqual(eff, "2026-12-24", "loaded the day before, it belongs to the cycle that starts next day")
        XCTAssertNil(NavDataUpdate.verify(url, as: .airspace, asOf: day24.addingTimeInterval(5 * 86_400)))
        let m = NavDataUpdate.meta(url)
        XCTAssertEqual([m["cycle"], m["effective"], m["expires"]], ["2026-12-24", "2026-12-24", "2027-01-21"])
        let f = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["features"] as? [[String: Any]])
        XCTAssertEqual(f.count, 1_100 + 1_300 + 1)
        let moa = try XCTUnwrap(f.first { $0["n"] as? String == "S-0" })
        XCTAssertEqual(moa["lo"] as? Int, 18_000); XCTAssertEqual(moa["hi"] as? Int, FAAAirspace.unlimited)
        XCTAssertEqual((moa["r"] as? [[[Double]]])?.first?.first, [35, -100], "latitude first")
    }

    func testLimitsAboveGroundAreMarkedInTheFile() throws {
        var r = replies()
        var page = try XCTUnwrap(r[4]["features"] as? [[String: Any]])
        page[0] = feature(0, ["TYPE_CODE": "R", "NAME": "R-LOW", "LOWER_VAL": "200", "LOWER_UOM": "FT", "LOWER_CODE": "SFC",
                              "UPPER_VAL": "1000", "UPPER_UOM": "FT", "UPPER_CODE": "SFC"])
        r[4]["features"] = page
        let doc = try JSONSerialization.jsonObject(with: Data(contentsOf: try build(r).url)) as? [String: Any]
        let rows = try XCTUnwrap(doc?["features"] as? [[String: Any]])
        let low = try XCTUnwrap(rows.first { $0["n"] as? String == "R-LOW" })
        XCTAssertEqual([low["lo"], low["hi"], low["lr"], low["hr"]].map { $0 as? Int }, [0, 1_000, 200, 1_000])
        XCTAssertEqual(rows.filter { $0["hr"] != nil || $0["lr"] != nil }.count, 1, "sea-level limits carry no mark")
    }

    func testDataLoadedForAnotherCycleIsNotCalledThisOne() throws {
        XCTAssertEqual(try build(replies(edited: day24.addingTimeInterval(-28 * 86_400))).eff, "2026-11-26")
        XCTAssertEqual(try build(replies(edited: day24.addingTimeInterval(28 * 86_400))).eff, "2027-01-21")
        XCTAssertEqual(try build(replies(edited: day24.addingTimeInterval(10 * 86_400))).eff, "2026-12-24", "a mid-cycle correction")
        XCTAssertEqual(try build(replies(edited: day24.addingTimeInterval(22 * 86_400))).eff, "2026-12-24", "a late correction")
        for layer in 11...13 {
            var r = replies(); r[layer] = ["editingInfo": ["dataLastEditDate": day24.addingTimeInterval(-28 * 86_400).timeIntervalSince1970 * 1_000]]
            XCTAssertThrowsError(try build(r), "every layer must be from the same cycle")
        }
    }

    func testAnythingShortIsRefused() {
        func refused(_ why: String, _ change: (inout [[String: Any]]) -> Void) {
            var r = replies(); change(&r); XCTAssertThrowsError(try build(r), why)
        }
        refused("an error reply arrives with status 200") { $0[1] = ["error": ["code": 400]] }
        refused("a page went missing") { $0[1] = ["features": []] }
        refused("the same page twice") { $0[1] = $0[0] }
        refused("the service stopped mid-page") { $0[0]["features"] = Array(($0[0]["features"] as! [Any]).prefix(300)) }
        refused("more rows than we ask for") { $0[3]["exceededTransferLimit"] = true }
        refused("special use gone") { for i in 4...6 { $0[i] = ["features": []] } }
        refused("undated") { $0[12] = ["editingInfo": [:]] }
        refused("the last special-use page came back short") { $0[5]["features"] = Array(($0[5]["features"] as! [Any]).dropLast(50)) }
        refused("no standing defense areas") { $0[7] = ["features": []]; $0[10] = ["count": 0] }
        refused("an area with no outline") {
            var f = $0[2]["features"] as! [[String: Any]]; f[0]["geometry"] = NSNull(); $0[2]["features"] = f
        }
        XCTAssertThrowsError(try build(replies(classRows: 700)), "far fewer than exist")
    }

    func testAltitudes() {
        XCTAssertEqual(FAAAirspace.feet(180, "FL", "STD", lower: false), 18_000)
        XCTAssertEqual(FAAAirspace.feet(500, "FT", "SFC", lower: true), 0)
        XCTAssertEqual(FAAAirspace.feet(500, "FT", "SFC", lower: false), 500)
        XCTAssertEqual(FAAAirspace.feet(-9_998, "FT", "MSL", lower: false), FAAAirspace.unlimited)
        XCTAssertNil(FAAAirspace.feet(nil, nil, nil, lower: true)); XCTAssertNil(FAAAirspace.feet(.infinity, nil, nil, lower: true))
    }

    func testSimplifyKeepsTheShapeAndTheEnds() {
        let line = (0...100).map { [35.0, -100 + Double($0) * 0.001] }
        XCTAssertEqual(FAAAirspace.simplify(line), [line[0], line[100]])
        let bent = [[35.0, -100.0], [35.1, -99.9], [35.0, -99.8]]
        XCTAssertEqual(FAAAirspace.simplify(bent), bent)
    }

    func testAThinnedLayerCannotInstall() throws {
        let (_, url) = try build(replies())
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        o["features"] = (o["features"] as! [[String: Any]]).filter { $0["c"] as? String != "MOA" }
        let thin = dir.appendingPathComponent("thin.json"); try JSONSerialization.data(withJSONObject: o).write(to: thin)
        XCTAssertEqual(NavDataUpdate.verify(thin, as: .airspace, asOf: day24.addingTimeInterval(5 * 86_400)), .failsInvariants)
    }

    func testTheMapReadsTheInstalledFile() {
        XCTAssertNotNil(NavDataUpdate.activeURL(.airspace))
        NavDatabase.primeAirspaceProvenance()
        XCTAssertEqual(NavDatabase.airspaceProvenance.cycle, NavDataUpdate.meta(NavDataUpdate.activeURL(.airspace)!)["cycle"])
    }
}
