import XCTest
import MapKit
import SQLite3
@testable import ATCTranscribe
#if canImport(MapLibre)
import MapLibre
#endif

/// Chart packs, from the download to what the map shows and says. Each test has its own library in its own folder,
/// with the network step replaced, so nothing here touches the real charts or the internet.
@MainActor
final class AuditChartsPackTests: XCTestCase {
    /// Stands in for the chart server. Files are held back until `open`, or fail with `error`.
    private final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [String] = [], _open: Set<String> = [], _error: Error?
        let body: Data, dir: URL
        init(body: Data, dir: URL) { self.body = body; self.dir = dir }
        private func with<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
        var asked: [String] { with { _asked } }
        func open(_ ids: String...) { with { _open.formUnion(ids) } }
        func fail(_ e: Error?) { with { _error = e } }
        func get(_ url: URL) async throws -> (URL, URLResponse) {
            let id = url.deletingPathExtension().lastPathComponent
            with { _asked.append(id) }
            for _ in 0..<500 {                                    // at most five seconds
                if let e = with({ _error }) { throw e }
                if with({ _open.contains(id) }) { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let tmp = dir.appendingPathComponent("\(UUID().uuidString).tmp")
            try body.write(to: tmp)
            guard let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { throw URLError(.unknown) }
            return (tmp, r)
        }
    }

    private var root: URL!, packs: URL!, incoming: URL!, body: Data!, host: Host!, library: ChartLibrary!
    private var suite = ""

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)")
        packs = root.appendingPathComponent("charts"); incoming = root.appendingPathComponent("incoming")
        for d in [packs, incoming] { try FileManager.default.createDirectory(at: try XCTUnwrap(d), withIntermediateDirectories: true) }
        body = try Self.pack(at: root.appendingPathComponent("made.mbtiles"))
        let host = Host(body: body, dir: incoming); self.host = host
        suite = "audit-\(UUID().uuidString)"
        library = ChartLibrary(folder: packs, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                               transport: { try await host.get($0) })
        NetworkActivity.shared.setPaused(.charts, false)
    }

    override func tearDown() async throws {
        host.fail(URLError(.notConnectedToInternet))              // lets anything still waiting go
        NetworkActivity.shared.setPaused(.charts, false)
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: helpers

    private static func pack(at url: URL) throws -> Data {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            create table metadata(name text, value text);
            create table tiles(zoom_level int, tile_column int, tile_row int, tile_data blob);
            insert into metadata values('minzoom','5'),('maxzoom','11'),('bounds','-106,39,-104,41');
            insert into tiles values(5,6,19,x'00');
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        return try Data(contentsOf: url)
    }

    private func day(_ offset: Int) -> (name: String, iso: String) {
        let d = Date().addingTimeInterval(Double(offset) * 86_400)
        let iso = DataProvenance.iso(d), p = iso.split(separator: "-")
        return ("\(p[1])-\(p[2])-\(p[0])", iso)
    }

    /// A list of two sectionals: West around 40N 105W, East around 40N 99W, 200 miles apart.
    private func list(_ cycle: String, next: (name: String, iso: String)? = nil, ids: [String] = ["West", "East"]) throws -> ChartCatalog {
        func entries(_ c: String) -> String {
            ids.enumerated().map { i, id in
                let w = -106 + 6 * i
                return #"{"id":"\#(id)_SEC","bounds":[\#(w),39,\#(w + 2),41],"bytes":\#(body.count),"path":"c/\#(c)/sectional/\#(id)_SEC.mbtiles"}"#
            }.joined(separator: ",")
        }
        var json = #"{"cycle":"\#(cycle)","sectional":[\#(entries(cycle))],"ifrLow":[],"ifrHigh":[]"#
        if let next {
            json += #","next":{"cycle":"\#(next.name)","effective":"\#(next.iso)","sectional":[\#(entries(next.name))],"ifrLow":[],"ifrHigh":[]}"#
        }
        return try JSONDecoder().decode(ChartCatalog.self, from: Data((json + "}").utf8))
    }

    private func save(_ id: String, _ cycle: String) throws { try body.write(to: packs.appendingPathComponent("\(id)_SEC-\(cycle).mbtiles")) }
    private func view(_ lon: Double) -> MKMapRect { ChartGeo.rect(around: Coord(lat: 40, lon: lon), radiusNM: 20) }
    private var west: MKMapRect { view(-105) }
    private var east: MKMapRect { view(-99) }
    private func entry(_ i: Int) throws -> ChartCatalog.Entry { try XCTUnwrap(library.catalog?.sectional[i]) }

    private func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<300 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), "timed out: \(what)")
    }

    // MARK: map-3, map-11: a route edit

    func testARouteEditKeepsTheChartOnScreen() async throws {
        let now = day(-10).name
        library.adoptServer(try list(now), live: true)
        try save("West", now)
        let store = ChartStore(library: library)
        await store.setLayer(.sectional, routeRects: [])
        await store.ensureVisible(west, layer: .sectional)
        XCTAssertEqual(store.readers.map(\.packID), ["West_SEC-\(now).mbtiles"])

        let edit = Task { await store.setLayer(.sectional, routeRects: [east, west]) }
        await until("the route's new pack is being fetched") { self.host.asked == ["East_SEC"] }
        XCTAssertEqual(store.readers.map(\.packID), ["West_SEC-\(now).mbtiles"], "the chart under the airplane stays")

        let again = Task { await store.setLayer(.sectional, routeRects: [east]) }
        try await Task.sleep(nanoseconds: 100_000_000)
        host.open("East_SEC")
        await edit.value; await again.value
        XCTAssertEqual(host.asked, ["East_SEC"], "two quick edits fetch the same pack once")
        XCTAssertEqual(store.readers.count, 2)
        XCTAssertEqual(store.phase, .ready)
    }

    func testChangingTheChartTypeStillClearsTheMap() async throws {
        let now = day(-10).name
        library.adoptServer(try list(now), live: true)
        try save("West", now)
        let store = ChartStore(library: library)
        await store.ensureVisible(west, layer: .sectional)
        XCTAssertEqual(store.readers.count, 1)
        await store.setLayer(.ifrLow, routeRects: [west])
        XCTAssertTrue(store.readers.isEmpty, "a sectional must never be left up under an IFR label")
    }

    func testTwoRequestsForOnePackShareOneTransfer() async throws {
        library.adoptServer(try list(day(-10).name), live: true)
        let e = try entry(0)
        let a = Task { await self.library.ensureOnDisk(e) }, b = Task { await self.library.ensureOnDisk(e) }
        await until("asked") { !self.host.asked.isEmpty }
        try await Task.sleep(nanoseconds: 60_000_000)
        host.open("West_SEC")
        let got = await (a.value, b.value)
        XCTAssertNotNil(got.0); XCTAssertEqual(got.0, got.1)
        XCTAssertEqual(host.asked, ["West_SEC"])
    }

    // MARK: map-7: what the pill says

    func testAFailedPackIsReportedWithAnotherOneMounted() async throws {
        let now = day(-10).name
        library.adoptServer(try list(now), live: true)
        try save("West", now)
        host.fail(URLError(.notConnectedToInternet))
        let store = ChartStore(library: library)
        await store.ensureVisible(west, layer: .sectional)
        XCTAssertEqual(store.phase, .ready)
        await store.ensureVisible(east, layer: .sectional)
        XCTAssertEqual(store.readers.count, 1)
        guard case .failed = store.phase else { return XCTFail("the chart in view failed, but the map says \(store.phase)") }
        await store.setLayer(.sectional, routeRects: [east, west])
        guard case .failed = store.phase else { return XCTFail("still failed after a route edit") }

        await store.ensureVisible(west, layer: .sectional)
        XCTAssertEqual(store.phase, .ready, "a pack that failed somewhere else says nothing about this chart")

        NetworkActivity.shared.setPaused(.charts, true)
        await store.ensureVisible(east, layer: .sectional)
        XCTAssertEqual(store.phase, .paused, "switched off by the pilot is not a failure")
    }

    // MARK: map-6: whose stop it was

    func testAPauseIsNotRememberedAsAStop() async throws {
        library.adoptServer(try list(day(-10).name), live: true)
        let e = try entry(0), cycle = library.cycle, net = NetworkActivity.shared
        let prefetch = Task { await self.library.ensureOnDisk(e, cycle: cycle, expectStamp: nil, priority: .background) }
        await until("prefetching") { self.host.asked.count == 1 }
        net.setPaused(.charts, true)
        let none = await prefetch.value
        XCTAssertNil(none)
        XCTAssertFalse(library.wasStopped(e.id), "the pack must load once charts are switched back on")
        net.setPaused(.charts, false)

        let asked = Task { await self.library.ensureOnDisk(e) }
        await until("asked again") { self.host.asked.count == 2 }
        let row = try XCTUnwrap(net.jobs.last { $0.label == "Chart pack: West SEC" && $0.state == .running })
        net.cancel(row.id)
        let stopped = await asked.value
        XCTAssertNil(stopped)
        XCTAssertTrue(library.wasStopped(e.id), "a stop the pilot tapped still holds")
    }

    // MARK: map-5: the pre-loaded cycle takes over

    func testAPreloadedCycleTakesOverOnTimeWithoutTheServer() async throws {
        let old = day(-60), new = day(-2)
        try save("West", old.name); try save("East", old.name); try save("West", new.name)
        let remembered = try list(old.name, next: new)
        UserDefaults(suiteName: suite)?.set(["West_SEC"], forKey: "atc.pinnedCharts")          // only West was pre-loaded

        library.adoptServer(remembered, live: true, now: Date().addingTimeInterval(-4 * 86_400))   // before the change
        XCTAssertEqual(library.cycle, old.name)
        XCTAssertEqual(library.readableURL(try entry(0))?.lastPathComponent, "West_SEC-\(old.name).mbtiles")

        library.rollIfInForce()                                    // the app stayed open across it, with no signal
        XCTAssertEqual(library.cycle, new.name)
        XCTAssertEqual(library.readableURL(try entry(0))?.lastPathComponent, "West_SEC-\(new.name).mbtiles")
        XCTAssertTrue(library.isCached(try entry(0)))
        XCTAssertEqual(library.readableURL(try entry(1))?.lastPathComponent, "East_SEC-\(old.name).mbtiles",
                       "the only copy of a chart is kept")
        XCTAssertTrue(library.isServedStale(try entry(1)), "and is still called old")
        XCTAssertTrue(library.servedProvenance.currency().isExpired)
        XCTAssertEqual(try entry(1).path, "c/\(new.name)/sectional/East_SEC.mbtiles", "a new download gets the new cycle")

        let relaunched = ChartLibrary(folder: packs, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                      transport: { _ in throw URLError(.notConnectedToInternet) })
        relaunched.adoptServer(remembered, live: false)            // the remembered list still names the old cycle
        XCTAssertEqual(relaunched.cycle, new.name)
    }

    func testAStagedCycleIsNotUsedEarlyOrWhenItWouldLoseALayer() throws {
        let c = try list("10-29-2026", next: ("12-24-2026", "2026-12-24"))
        let start = try XCTUnwrap(ChartCatalog.cycleDate("12-24-2026")).addingTimeInterval(9 * 3600 + 60)
        XCTAssertEqual(c.rolled(asOf: start.addingTimeInterval(-1)).cycle, "10-29-2026")
        XCTAssertEqual(c.rolled(asOf: start).cycle, "12-24-2026")
        XCTAssertNil(c.rolled(asOf: start).next)
        let hollow = try JSONDecoder().decode(ChartCatalog.self, from: Data(#"""
            {"cycle":"10-29-2026","sectional":[{"id":"A_SEC","bounds":[0,0,1,1],"bytes":1,"path":"sectional/A_SEC.mbtiles"}],"ifrLow":[],
             "next":{"cycle":"12-24-2026","effective":"2026-12-24","sectional":[],"ifrLow":[]}}
            """#.utf8))
        XCTAssertEqual(hollow.rolled(asOf: start).cycle, "10-29-2026", "old and labeled beats gone")
    }

    // MARK: map-12: the pre-load switch

    func testTheLastSwitchOffStopsThePreload() async throws {
        let policy = DownloadPolicy.shared, wifi = policy.wifiOnly, pre = policy.precacheNextCycle
        policy.wifiOnly = false; policy.precacheNextCycle = true
        defer { policy.wifiOnly = wifi; policy.precacheNextCycle = pre }
        let allowed = await policy.verdict(.background).isAllowed
        try XCTSkipUnless(allowed, "this machine is offline")
        let now = day(-10).name, ids = ["A", "B", "C"]
        UserDefaults(suiteName: suite)?.set(ids.map { "\($0)_SEC" }, forKey: "atc.pinnedCharts")
        library.adoptServer(try list(now, next: day(20), ids: ids), live: true)

        await library.precacheNextCycle()                           // on
        await until("first pack") { self.host.asked == ["A_SEC"] }
        library.cancelPrecache()                                    // off, with that pack still coming
        await library.precacheNextCycle()                           // on again
        try await Task.sleep(nanoseconds: 50_000_000)
        host.open("A_SEC")
        await until("second pack") { self.host.asked.last == "B_SEC" }
        try await Task.sleep(nanoseconds: 100_000_000)
        guard case .running = library.precache else { return XCTFail("the finished run spoke for the new one: \(library.precache)") }
        library.cancelPrecache()                                    // off for good
        host.open("B_SEC", "C_SEC")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(host.asked.contains("C_SEC"), "nothing more may be fetched once it is off")
        XCTAssertEqual(library.precache, .idle)
    }

    // MARK: data-9: the size the server promised

    func testAPackOfTheWrongSizeIsNotKept() async throws {
        let made = root.appendingPathComponent("made.mbtiles")
        XCTAssertTrue(ChartLibrary.isWhole(made, bytes: body.count, stamp: nil))
        XCTAssertTrue(ChartLibrary.isWhole(made, bytes: 0, stamp: nil), "no size given: nothing to compare")
        XCTAssertFalse(ChartLibrary.isWhole(made, bytes: body.count + 1, stamp: nil))
        XCTAssertFalse(ChartLibrary.isWhole(root.appendingPathComponent("none"), bytes: 5, stamp: nil))

        let cycle = day(-10).name, json = #"{"cycle":"\#(cycle)","sectional":[{"id":"West_SEC","bounds":[-106,39,-104,41],"bytes":99,"path":"sectional/West_SEC.mbtiles"}],"ifrLow":[]}"#
        library.adoptServer(try JSONDecoder().decode(ChartCatalog.self, from: Data(json.utf8)), live: true)
        host.open("West_SEC")
        let got = await library.ensureOnDisk(try entry(0))
        XCTAssertNil(got)
        XCTAssertFalse(library.isCached(try entry(0)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: incoming.path), [], "and its file is gone")
    }

    // MARK: map-2: the overview chart

    func testTheOverviewChartSaysHowOldItIs() throws {
        let meta = ["cycle": "07-09-2026", "effective": "2026-07-09", "expires": "2026-09-03"]
        func at(_ s: String) throws -> Date { try XCTUnwrap(DataProvenance.date(s)).addingTimeInterval(12 * 3600) }
        let old = try XCTUnwrap(OverviewChart.notice(metadata: meta, covered: false, asOf: try at("2026-12-29")))
        XCTAssertEqual(old, OverviewChart(text: "Overview chart, cycle 07-09-2026, expired", isCurrent: false))
        let fresh = try XCTUnwrap(OverviewChart.notice(metadata: meta, covered: false, asOf: try at("2026-08-01")))
        XCTAssertEqual(fresh, OverviewChart(text: "Overview chart, cycle 07-09-2026", isCurrent: true))
        XCTAssertNil(OverviewChart.notice(metadata: meta, covered: true, asOf: try at("2026-12-29")))
        XCTAssertEqual(OverviewChart.notice(metadata: ["cycle": "07-09-2026"], covered: false, asOf: try at("2026-12-29")), old,
                       "with only a cycle, the 56 days are counted from it")
        XCTAssertEqual(OverviewChart.notice(metadata: [:], covered: false)?.isCurrent, false, "undated is not current")
        XCTAssertEqual(OverviewChart.notice(metadata: meta, covered: false, asOf: try at("2026-07-01"))?.isCurrent, false)
    }

    func testAPackCountsOnlyWhereAndWhenItDraws() {
        let here = MKMapPoint(CLLocationCoordinate2D(latitude: 40, longitude: -105))
        XCTAssertTrue(OverviewChart.covered(here, tileZoom: 9, packs: [(west, 5)]))
        XCTAssertFalse(OverviewChart.covered(here, tileZoom: 9, packs: [(east, 5)]))
        XCTAssertFalse(OverviewChart.covered(here, tileZoom: 4, packs: [(west, 5)]), "zoomed out past the pack's first level")
    }

    func testEveryBundledOverviewChartCanBeDated() throws {
        for name in ["vfr_base", "ifrlow_base", "ifrhigh_base"] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: "mbtiles", subdirectory: "basemap"), name)
            let m = try XCTUnwrap(MBTilesReader(path: url.path)).metadata
            XCTAssertNotNil(ChartCatalog.cycleDate(m["cycle"] ?? ""), "\(name) has no cycle")
            XCTAssertNotNil(DataProvenance.date(m["expires"]), "\(name) has no expiry date")
        }
    }

    // MARK: map-13: an amended TFR

    #if canImport(MapLibre)
    func testMovingAnyCornerOfATFRRedrawsIt() {
        func tfr(_ far: Coord, top: Int = 5000) -> TFR {
            TFR(id: "6/5198", type: .hazards, title: "T", polygon: [Coord(lat: 40, lon: -105), far, Coord(lat: 41, lon: -105)],
                floorFt: 0, ceilingFt: top)
        }
        let sig = MapLibreChartView.Coordinator.tfrSignature
        let was = sig([tfr(Coord(lat: 41, lon: -104))])
        XCTAssertEqual(was, sig([tfr(Coord(lat: 41, lon: -104))]))
        XCTAssertNotEqual(was, sig([tfr(Coord(lat: 41, lon: -103.5))]), "a far corner moved")
        XCTAssertNotEqual(was, sig([tfr(Coord(lat: 41, lon: -104), top: 8000)]))
        XCTAssertNotEqual(was, sig([]))
    }
    #endif
}
