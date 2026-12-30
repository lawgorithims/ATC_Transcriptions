import XCTest
import MapKit
@testable import ATCTranscribe

/// The on-device chart fallback: FAA zip in, chart pack out, and the rules for when it is used.
///
/// The fixture is a tiny sheet written by GDAL in the exact layout the FAA uses for sectionals (8-bit palette,
/// LZW, Lambert conformal conic), zipped with a stray .htm the way the FAA does. It is 1200 px square at 42 m,
/// centred on 34N 105W, with a different flat colour in each quarter, so a flipped or shifted result is obvious.
final class FAAChartFallbackTests: XCTestCase {
    private var dir: URL!
    private var zip: URL { dir.appendingPathComponent("faa.zip") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("faa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try XCTUnwrap(Data(base64Encoded: Self.fixture, options: .ignoreUnknownCharacters)).write(to: zip)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func compile(_ panel: ChartPanel, cancelled: @escaping () -> Bool = { false }) throws -> URL {
        let out = dir.appendingPathComponent("out.mbtiles")
        _ = try FAAChartCompiler.compile(zip: zip, tiffNamed: nil, panel: panel, cycle: "12-24-2026", to: out,
                                         workDir: dir.appendingPathComponent("work"), threads: 2, isCancelled: cancelled)
        return out
    }

    /// Colour (r, g, b, a) the pack shows at a place, at its deepest zoom.
    private func pixel(_ r: MBTilesReader, _ lat: Double, _ lon: Double) throws -> [UInt8]? {
        let n = Double(1 << r.maxZoom), p = lat * .pi / 180
        let fx = (lon + 180) / 360 * n, fy = (1 - log(tan(p) + 1 / cos(p)) / .pi) / 2 * n
        guard let d = r.tileData(z: r.maxZoom, x: Int(fx), y: Int(fy)) else { return nil }
        let img = try XCTUnwrap(UIImage(data: d)?.cgImage)
        var px = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let ix = floor((fx - floor(fx)) * 256), iy = floor((fy - floor(fy)) * 256)
        c.draw(img, in: CGRect(x: -ix, y: iy - 255, width: 256, height: 256))
        return px
    }

    private func assertColour(_ got: [UInt8]?, _ want: [Int], _ what: String, line: UInt = #line) {
        guard let got else { return XCTFail("\(what): no tile", line: line) }
        for i in 0..<3 { XCTAssertEqual(Double(got[i]), Double(want[i]), accuracy: 30, "\(what) channel \(i)", line: line) }
    }

    // MARK: The compiler

    func testCompilesAnFAASheetTheRightWayUpAndInTheRightPlace() throws {
        let r = try XCTUnwrap(MBTilesReader(path: try compile(ChartPanel()).path))
        XCTAssertTrue(r.hasTiles)
        XCTAssertEqual(r.metadata["faa_cycle"], "12-24-2026")
        XCTAssertEqual(r.metadata["built_by"], "device")
        XCTAssertEqual(r.maxZoom, 12); XCTAssertEqual(r.minZoom, 5)
        // Quarter centres are 12.6 km from the middle.
        assertColour(try pixel(r, 34.1137, -105.1365), [200, 40, 40], "north-west is red")
        assertColour(try pixel(r, 34.1137, -104.8635), [40, 180, 40], "north-east is green")
        assertColour(try pixel(r, 33.8863, -105.1365), [40, 40, 200], "south-west is blue")
        assertColour(try pixel(r, 33.8863, -104.8635), [220, 220, 40], "south-east is yellow")
        // 1 km either side of the centre lines: a shift of more than a few pixels would cross them.
        assertColour(try pixel(r, 34.009, -105.011), [200, 40, 40], "just north-west of centre")
        assertColour(try pixel(r, 33.991, -104.989), [220, 220, 40], "just south-east of centre")
        for z in 5...12 { XCTAssertGreaterThan(r.tileCount(z: z), 0, "zoom \(z) is missing") }
    }

    func testCutsAwayEverythingOutsideTheMapPanel() throws {
        var p = ChartPanel(); p.w = -105
        let r = try XCTUnwrap(MBTilesReader(path: try compile(p).path))
        assertColour(try pixel(r, 34.1137, -104.8635), [40, 180, 40], "inside the panel is kept")
        XCTAssertEqual(try pixel(r, 34.05, -105.02)?[3] ?? 0, 0, "outside the panel is transparent, so the next chart shows")
        XCTAssertGreaterThanOrEqual(MKMapPoint(x: r.bounds.minX, y: r.bounds.minY).coordinate.longitude, -105.0001)
    }

    func testAnInsetIsCutAndATabIsKept() {
        var p = ChartPanel(); p.s = 34
        p.cut = [[[0, 0], [10, 0], [10, 10], [0, 10]]]; p.add = [[[20, -10], [30, -10], [30, 0], [20, 0]]]
        XCTAssertFalse(p.contains(lat: 35, lon: -100, e: 5, n: 5))
        XCTAssertTrue(p.contains(lat: 35, lon: -100, e: 15, n: 5))
        XCTAssertTrue(p.contains(lat: 33, lon: -100, e: 25, n: -5), "a tab is map even south of the border")
        XCTAssertFalse(p.contains(lat: 33, lon: -100, e: 15, n: -5))
    }

    func testDamagedOrCancelledBuildsLeaveNoPack() throws {
        let good = try Data(contentsOf: zip), out = dir.appendingPathComponent("out.mbtiles").path
        XCTAssertThrowsError(try compile(ChartPanel(), cancelled: { true }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: out))
        try good.prefix(good.count / 2).write(to: zip)
        XCTAssertThrowsError(try compile(ChartPanel()), "a truncated download")
        var bad = good; bad[good.count / 2] ^= 0xFF
        try bad.write(to: zip)
        XCTAssertThrowsError(try compile(ChartPanel()), "a flipped byte must fail the CRC, not draw a wrong chart")
        try Data("<html>Sign in to Wi-Fi</html>".utf8).write(to: zip)
        XCTAssertThrowsError(try compile(ChartPanel()), "a captive portal page")
        XCTAssertFalse(FileManager.default.fileExists(atPath: out))
    }

    // MARK: The table and the FAA's addresses

    func testTheTableCoversEveryPublishedChart() {
        let t = ChartPanel.bundled
        XCTAssertEqual(t.count, 86)
        let c = ChartCatalog(faaCycle: "12-24-2026", panels: t)
        XCTAssertEqual([c.sectional.count, c.ifrLow.count, c.ifrHigh.count], [37, 37, 12])
        XCTAssertNil(c.next)
        for e in c.entries {
            XCTAssertEqual(e.bounds.count, 4, e.id); XCTAssertGreaterThan(e.bytes, 1_000_000, e.id)
            XCTAssertNotNil(FAAChartSource.zipURL(e.id, cycle: c.cycle), e.id)
            XCTAssertTrue((8...13).contains(t[e.id]?.z ?? 0), e.id)
        }
        XCTAssertEqual(c.sectional.first?.capability, .vfrCharts)
        XCTAssertEqual(c.ifrLow.first?.capability, .ifrLowCharts)
        XCTAssertEqual(c.ifrHigh.first?.capability, .ifrHighCharts)
    }

    func testFAAAddresses() {
        func u(_ id: String) -> String? { FAAChartSource.zipURL(id, cycle: "12-24-2026")?.absoluteString }
        XCTAssertEqual(u("New_York_SEC"), "https://aeronav.faa.gov/visual/12-24-2026/sectional-files/New_York.zip")
        XCTAssertEqual(u("Dallas_Ft_Worth_SEC"), "https://aeronav.faa.gov/visual/12-24-2026/sectional-files/Dallas-Ft_Worth.zip")
        XCTAssertEqual(u("ENR_L06N"), "https://aeronav.faa.gov/enroute/12-24-2026/ENR_L06.zip", "both halves share a zip")
        XCTAssertEqual(u("ENR_H04"), "https://aeronav.faa.gov/enroute/12-24-2026/ENR_H04.zip")
        XCTAssertNil(u("something_else"))
    }

    func testCycleCalendar() {
        func c(_ s: String) -> String { FAAChartSource.cycle(asOf: ISO8601DateFormatter().date(from: s)!) }
        XCTAssertEqual(c("2026-12-24T09:00:59Z"), "10-29-2026", "one second before the changeover")
        XCTAssertEqual(c("2026-12-24T09:01:00Z"), "12-24-2026")
        XCTAssertEqual(c("2026-09-03T12:00:00Z"), "09-03-2026")
        XCTAssertEqual(c("2027-02-18T10:00:00Z"), "02-18-2027")
        XCTAssertEqual(c("2027-04-15T10:00:00Z"), "04-15-2027")
    }

    // MARK: When the server takes over again

    func testServerWinsOnceItHasTheSameCycleOrNewer() {
        let old = ChartCatalog.cycleDate("09-03-2026"), now = ChartCatalog.cycleDate("12-24-2026")
        XCTAssertFalse(FAAChartSource.serverHasCaughtUp(server: old, built: now))
        XCTAssertFalse(FAAChartSource.serverHasCaughtUp(server: nil, built: now), "an unreadable cycle is not newer")
        XCTAssertTrue(FAAChartSource.serverHasCaughtUp(server: now, built: now))
        XCTAssertTrue(FAAChartSource.serverHasCaughtUp(server: now, built: old))
        XCTAssertTrue(FAAChartSource.serverHasCaughtUp(server: old, built: nil), "never built: always the server")
    }

    private static let fixture = """
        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
        """

    // MARK: what the pilot is told, and stopping

    func testAnOlderPackStillOnTheMapKeepsTheWarningUp() {
        let day = ISO8601DateFormatter().date(from: "2026-12-29T00:00:00Z")!
        let now = ChartCatalog(faaCycle: "12-24-2026", panels: ChartPanel.bundled).provenance
        XCTAssertFalse(ChartLibrary.served(now, stale: []).currency(asOf: day).isExpired)
        let mixed = ChartLibrary.served(now, stale: ["10-29-2026", "09-03-2026"])
        XCTAssertEqual(mixed.cycle, "09-03-2026", "the oldest pack drawn speaks for the map")
        XCTAssertTrue(mixed.currency(asOf: day).isExpired)
        XCTAssertTrue(ChartLibrary.served(now, stale: ["2607"]).currency(asOf: day).isExpired, "undatable is not current")
    }

    func testNoSignalIsNotADeadServer() {
        XCTAssertFalse(ChartLibrary.isServerFault(URLError(.notConnectedToInternet)))
        XCTAssertFalse(ChartLibrary.isServerFault(URLError(.networkConnectionLost)))
        for c in [URLError.Code.cannotFindHost, .cannotConnectToHost, .timedOut, .badServerResponse] {
            XCTAssertTrue(ChartLibrary.isServerFault(URLError(c)))
        }
    }

    @MainActor func testCancellingABuildStopsItsTransferButNotEveryoneElses() async throws {
        let q = NetworkActivity()          // its own queue: the app's is busy with real traffic
        for ends in [true, false] {
            let label = "cancel-\(UUID())"
            let t = Task { try await q.run(label, category: .other, endsWithCaller: ends) { try await Task.sleep(nanoseconds: 1_500_000_000) } }
            for _ in 0..<100 where q.jobs.first(where: { $0.label == label })?.state != .running { try await Task.sleep(nanoseconds: 10_000_000) }
            let began = Date(); t.cancel(); _ = try? await t.value
            if ends { XCTAssertLessThan(Date().timeIntervalSince(began), 1) }
            else { XCTAssertGreaterThan(Date().timeIntervalSince(began), 1) }
        }
    }

    func testAPackThatIsNewerThanTheListIsNeitherDeletedNorCalledCurrentForTheRest() {
        let day = ISO8601DateFormatter().date(from: "2026-12-29T00:00:00Z")!
        let old = ChartCatalog(faaCycle: "10-29-2026", panels: ChartPanel.bundled).provenance
        XCTAssertTrue(ChartLibrary.served(old, stale: ["12-24-2026"]).currency(asOf: day).isExpired)
        let names = ["A-10-29-2026.mbtiles", "A-12-24-2026.mbtiles", "A-09-03-2026.mbtiles", "A-2607.mbtiles",
                     "B-09-03-2026.mbtiles", "catalog.json"]
        XCTAssertEqual(ChartLibrary.superseded(names, by: "10-29-2026"), ["A-09-03-2026.mbtiles", "A-2607.mbtiles"],
                       "only older copies of a pack that is itself saved")
    }

    /// Runs on the main actor, so without the check in `waitForTurn` this never returns.
    @MainActor func testAnAlreadyCancelledCallerDoesNotSpinTheQueue() async {
        let q = NetworkActivity()          // its own queue: the app's is busy with real traffic
        q.setPaused(.other, true)
        let t = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await q.run("spin-\(UUID())", category: .other) { 1 }
        }
        do { _ = try await t.value; XCTFail("must not run") } catch { XCTAssertTrue(error is CancellationError) }
    }
}
