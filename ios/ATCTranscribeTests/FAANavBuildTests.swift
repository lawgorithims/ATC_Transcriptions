import XCTest
@testable import ATCTranscribe

/// Rules of the on-device navigation build. Row-for-row parity with the Python builders is checked against a full
/// real cycle by `testLiveBuild…` below (FAA_LIVE=1), because a cut-down source is refused by design.
final class FAANavBuildTests: XCTestCase {
    private func at(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    func testCycleInForce() {
        func c(_ s: String) -> FAANavCompiler.Cycle { .inForce(asOf: at(s)) }
        XCTAssertEqual(c("2026-12-29T00:00:00Z"), .init(id: "2613", effective: "2026-12-24", expires: "2027-01-21"))
        XCTAssertEqual(c("2026-12-24T09:00:59Z").id, "2612", "not before 0901Z on the day")
        XCTAssertEqual(c("2026-12-24T09:01:00Z").id, "2613")
        XCTAssertEqual(c("2027-01-21T10:00:00Z").id, "2701", "numbering restarts with the year")
        XCTAssertEqual(c("2026-07-09T10:00:00Z").id, "2607")
    }

    func testFAAAddresses() {
        let c = FAANavCompiler.Cycle.inForce(asOf: at("2026-12-29T00:00:00Z"))
        XCTAssertEqual(FAANavCompiler.sources(.cifp, c).map(\.absoluteString), ["https://aeronav.faa.gov/Upload_313-d/cifp/CIFP_261224.zip"])
        XCTAssertEqual(FAANavCompiler.sources(.procedures, c).map(\.absoluteString), ["https://aeronav.faa.gov/d-tpp/2613/xml_data/d-TPP_Metafile.xml"])
        XCTAssertEqual(FAANavCompiler.sources(.apt, c).map(\.lastPathComponent), ["24_Dec_2026_APT_CSV.zip", "24_Dec_2026_FRQ_CSV.zip"])
    }

    func testApproachNamesMatchTheServerBuilder() {
        let want: [(String, String, String)] = [
            ("H33LX", "RNAV (RNP) X RWY 33L", "33L"), ("R22-Z", "RNAV (GPS) Z RWY 22", "22"), ("R22R", "RNAV (GPS) RWY 22R", "22R"),
            ("I04R", "ILS RWY 04R", "04R"), ("X20R", "LDA RWY 20R", "20R"), ("R027", "COPTER RNAV (GPS) 027", ""),
            ("RNV-A", "RNAV (GPS)-A", ""), ("VDMA", "VOR/DME-A", ""), ("LBC-B", "LOC BC-B", ""), ("", "", "")]
        for (id, name, rwy) in want {
            let got = FAANavCompiler.approachName(id)
            XCTAssertEqual(got.name, name, id); XCTAssertEqual(got.runway, rwy, id)
        }
    }

    func testOnlyOfferedWhenBehindTheCycleInForce() {
        let c = FAANavCompiler.Cycle.inForce(asOf: at("2026-12-29T00:00:00Z"))
        XCTAssertTrue(NavDataLibrary.isBehind("2026-11-26", c)); XCTAssertTrue(NavDataLibrary.isBehind(nil, c))
        XCTAssertFalse(NavDataLibrary.isBehind("2026-12-24", c)); XCTAssertFalse(NavDataLibrary.isBehind("2027-01-21", c))
    }

    func testCancelledPlatesAreNotListed() {
        XCTAssertGreaterThan(Procedures.forAirport("KBZN").count, 5)
        for a in ["KBZN", "KALB", "KAPA", "33N", "09J"] {
            XCTAssertFalse(Procedures.forAirport(a).contains { $0.pdf == "DELETED_JOB.PDF" }, a)
        }
    }

    func testJunkIsRefusedAndLeavesNothing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = FAANavCompiler.Cycle.inForce(asOf: at("2026-12-29T00:00:00Z")), junk = dir.appendingPathComponent("junk")
        for body in ["<html>Sign in to Wi-Fi</html>", "", "<digital_tpp cycle=\"2613\" from_edate=\"0901Z  12/24/26\" to_edate=\"0901Z  01/21/27\"></digital_tpp>"] {
            try Data(body.utf8).write(to: junk)
            for d in NavDataUpdate.Dataset.allCases {
                let out = dir.appendingPathComponent("out")
                XCTAssertThrowsError(try FAANavCompiler.build(d, from: FAANavCompiler.sources(d, c).map { _ in junk }, cycle: c, workDir: dir, to: out))
                XCTAssertFalse(FileManager.default.fileExists(atPath: out.path))
            }
        }
    }

    /// The real thing, end to end on this device: about 35 MB from the FAA, then the installer's own checks.
    func testLiveBuildPassesTheInstallersChecks() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FAA_LIVE"] == "1", "downloads from the real FAA site")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = FAANavCompiler.Cycle.inForce(asOf: Date())
        for d in NavDataUpdate.Dataset.allCases {
            var files: [URL] = []
            for (i, u) in FAANavCompiler.sources(d, c).enumerated() {
                let (tmp, resp) = try await URLSession.shared.download(from: u)
                XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200, u.absoluteString)
                let f = dir.appendingPathComponent("\(d.rawValue)-\(i)"); try FileManager.default.moveItem(at: tmp, to: f); files.append(f)
            }
            let out = dir.appendingPathComponent("\(d.rawValue).\(d.fileExtension)")
            try FAANavCompiler.build(d, from: files, cycle: c, workDir: dir, to: out)
            XCTAssertNil(NavDataUpdate.verify(out, as: d), d.rawValue)
            XCTAssertEqual(NavDataUpdate.meta(out)["effective"], c.effective)
        }
    }
}
