import XCTest
@testable import ATCTranscribe

/// The offline plate cache (PlateStore) + the bundled d-TPP index (Procedures). The network download
/// itself is not unit-tested (it hits FAA); these cover the cache keying, freshness, and pruning.
final class PlateStoreTests: XCTestCase {

    private func proc(_ pdf: String, _ cat: AirportProcedure.Category = .approach) -> AirportProcedure {
        let code: String
        switch cat {
        case .approach: code = "IAP"; case .departure: code = "DP"; case .arrival: code = "STR"
        case .airport: code = "APD"; case .other: code = "DVA"
        }
        return AirportProcedure(code: code, name: "TEST \(pdf)", pdf: pdf)
    }

    func testChartCodeBuckets() {
        func cat(_ code: String, _ name: String = "X") -> AirportProcedure.Category {
            AirportProcedure(code: code, name: name, pdf: "P.PDF").category
        }
        XCTAssertEqual(cat("IAP"), .approach)
        XCTAssertEqual(cat("CVFP"), .approach)
        XCTAssertEqual(cat("DP"), .departure)
        XCTAssertEqual(cat("ODP"), .departure)
        XCTAssertEqual(cat("STR"), .arrival)                 // FAA codes arrivals "STR", not "STAR"
        XCTAssertEqual(cat("APD"), .airport)
        XCTAssertEqual(cat("HOT"), .airport)
        XCTAssertEqual(cat("LAH"), .airport)
        // The shared MIN booklet is split by its chart name.
        XCTAssertEqual(cat("MIN", "TAKEOFF MINIMUMS"), .departure)
        XCTAssertEqual(cat("MIN", "ALTERNATE MINIMUMS"), .arrival)
        XCTAssertEqual(cat("MIN", "DIVERSE VECTOR AREA"), .other)
        XCTAssertEqual(cat("DVA"), .other)
    }

    func testBundledIndexHasArrivalsAndAirportCharts() throws {
        try XCTSkipIf(Procedures.airportCount == 0, "no bundled d-TPP index in the test host")
        let bos = Procedures.forAirport("KBOS")
        try XCTSkipIf(bos.isEmpty, "KBOS not in the bundled index")
        XCTAssertTrue(bos.contains { $0.category == .arrival }, "KBOS must now publish arrivals (STR)")
        XCTAssertTrue(bos.contains { $0.category == .airport }, "KBOS must have airport charts (APD)")
    }

    func testLocalURLKeysByPdfAndCycle() throws {
        try XCTSkipIf(Procedures.cycle.isEmpty, "no bundled d-TPP cycle in the test host")
        let url = try XCTUnwrap(PlateStore.localURL(proc("00058IL4R.PDF")))
        XCTAssertEqual(url.pathExtension.lowercased(), "pdf")
        XCTAssertEqual(url.lastPathComponent, "00058IL4R-\(Procedures.cycle).pdf",
                       "plate cache file must be keyed by pdf stem + chart cycle")
        XCTAssertTrue(url.deletingLastPathComponent().lastPathComponent == "plates")
    }

    func testLocalURLNilForEmptyPdf() {
        XCTAssertNil(PlateStore.localURL(proc("")), "no pdf reference → nothing to cache")
    }

    func testIsCachedFalseWhenAbsent() throws {
        try XCTSkipIf(Procedures.cycle.isEmpty, "no bundled d-TPP cycle in the test host")
        // A random pdf name is never on disk.
        XCTAssertFalse(PlateStore.isCached(proc("ZZNONEXISTENT9.PDF")))
    }

    // MARK: - Plates left behind by a cycle change

    private let inEffect = Date(timeIntervalSince1970: 1_000)
    private let published: () -> Set<String> = { ["AAA", "BBB", "CCC", "WILKES-BARRE"] }

    private func plateFolder(_ names: String...) throws -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("plates-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        for n in names { try Data("%PDF".utf8).write(to: d.appendingPathComponent(n)) }
        return d
    }
    private func pdfs(_ d: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: d.path).filter { $0.hasSuffix(".pdf") })
    }
    private func reconcile(_ d: URL, current: String = "2613", now: Date = Date()) -> Int {
        PlateStore.reconcileEarlierCycles(in: d, current: current, effective: inEffect, now: now,
                                          published: published)
    }

    func testOldCyclePlatesAreCountedThenPrunedAndTheCountSurvives() throws {
        // AAA is on hand from two old cycles: one plate to download again, not two.
        let d = try plateFolder("AAA-2611.pdf", "AAA-2612.pdf", "WILKES-BARRE-2611.pdf", "CCC-2613.pdf")
        XCTAssertEqual(reconcile(d), 2)
        XCTAssertEqual(try pdfs(d), ["CCC-2613.pdf"], "only the current cycle's file is kept")
        XCTAssertEqual(reconcile(d), 2, "the notice outlives the files it was counted from")
    }

    func testDownloadingAgainClearsTheNotice() throws {
        let d = try plateFolder("AAA-2611.pdf", "BBB-2611.pdf")
        XCTAssertEqual(reconcile(d), 2)
        try Data("%PDF".utf8).write(to: d.appendingPathComponent("AAA-2613.pdf"))
        XCTAssertEqual(reconcile(d), 1)
        try Data("%PDF".utf8).write(to: d.appendingPathComponent("BBB-2613.pdf"))
        XCTAssertEqual(reconcile(d), 0)
    }

    func testNothingIsPrunedBeforeTheNewCycleTakesEffect() throws {
        let d = try plateFolder("AAA-2612.pdf")
        XCTAssertEqual(reconcile(d, now: inEffect.addingTimeInterval(-1)), 1, "it still cannot be opened")
        XCTAssertEqual(try pdfs(d), ["AAA-2612.pdf"], "but the earlier cycle is still in date")
    }

    func testNothingIsPrunedWhenTheCountCannotBeStored() throws {
        let d = try plateFolder("AAA-2611.pdf")
        // A folder where the list belongs makes the write fail.
        try FileManager.default.createDirectory(at: d.appendingPathComponent("earlier-cycle-plates.json/x"),
                                                withIntermediateDirectories: true)
        XCTAssertEqual(reconcile(d), 1)
        XCTAssertEqual(try pdfs(d), ["AAA-2611.pdf"])
    }

    func testPlatesTheFAANoLongerPublishesAreNotAskedFor() throws {
        let d = try plateFolder("ZZZ-2611.pdf", "AAA-2611.pdf")
        XCTAssertEqual(reconcile(d), 1, "ZZZ cannot be downloaded again")
        XCTAssertEqual(try pdfs(d), [])
    }

    func testANewerCycleAndUnknownNamesAreLeftAlone() throws {
        let d = try plateFolder("AAA-2701.pdf", "notes.pdf", "BBB-draft.pdf")
        XCTAssertEqual(reconcile(d), 0)
        XCTAssertEqual(try pdfs(d).count, 3)
    }

    func testDismissingTheNoticeForgetsThePlates() throws {
        let d = try plateFolder("AAA-2611.pdf")
        XCTAssertEqual(reconcile(d), 1)
        PlateStore.forgetEarlierCycles(in: d)
        XCTAssertEqual(reconcile(d), 0)
    }

    func testTheNoticeReadsForOneAndForMany() {
        XCTAssertTrue(DownloadsView.earlierPlatesNotice(1).hasPrefix("1 saved plate is from an earlier cycle"))
        XCTAssertTrue(DownloadsView.earlierPlatesNotice(42).hasPrefix("42 saved plates are from an earlier cycle"))
    }

    // MARK: - Procedures (the bundled plate index)

    func testProceduresIndexLoadsAndReferencesPlates() throws {
        try XCTSkipIf(Procedures.airportCount == 0, "procedures.json not bundled in the test host")
        // A large hub always publishes approaches; pick one that's certainly in the index.
        let plates = Procedures.forAirport("KBOS")
        try XCTSkipIf(plates.isEmpty, "KBOS not in the bundled cycle")
        XCTAssertTrue(plates.contains { $0.category == .approach }, "KBOS must publish approach plates")
        let iap = try XCTUnwrap(plates.first { $0.category == .approach })
        XCTAssertFalse(iap.pdf.isEmpty)
        let url = try XCTUnwrap(iap.plateURL)
        XCTAssertTrue(url.absoluteString.hasPrefix("https://aeronav.faa.gov/d-tpp/"),
                      "plate URL must point at the FAA d-TPP for the bundled cycle")
    }
}
