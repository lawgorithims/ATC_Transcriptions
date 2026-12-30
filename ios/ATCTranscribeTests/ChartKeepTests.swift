import XCTest
import MapKit
import SQLite3
@testable import ATCTranscribe

/// Charts on the device: kept until the pilot removes them, never the last copy lost, and a download of everything
/// that ends by saying what is missing and finishes by itself later. Each test has its own library in its own
/// folder, with the network, the connection and the free space replaced.
@MainActor
final class ChartKeepTests: XCTestCase {
    /// Stands in for the chart server and for the connection. A pack arrives at once unless it is in `broken`.
    final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [String] = [], _broken: Set<String> = [], _held: Set<String> = [], _list: Data?
        private var _verdict = DownloadPolicy.Verdict.allowed, _free: Int64?
        let body: Data, dir: URL
        init(body: Data, dir: URL) { self.body = body; self.dir = dir }
        private func with<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
        var asked: [String] { with { _asked } }
        func forget() { with { _asked = [] } }
        var broken: Set<String> { get { with { _broken } } set { with { _broken = newValue } } }
        var held: Set<String> { get { with { _held } } set { with { _held = newValue } } }
        var list: Data? { get { with { _list } } set { with { _list = newValue } } }
        var verdict: DownloadPolicy.Verdict { get { with { _verdict } } set { with { _verdict = newValue } } }
        var free: Int64? { get { with { _free } } set { with { _free = newValue } } }

        func get(_ url: URL) async throws -> (URL, URLResponse) {
            if url == ChartCatalog.url {
                guard let list else { throw URLError(.cannotConnectToHost) }
                return try answer(url, list)
            }
            let id = url.deletingPathExtension().lastPathComponent
            with { _asked.append(id) }
            for _ in 0..<500 where held.contains(id) { try await Task.sleep(nanoseconds: 10_000_000) }
            if broken.contains(id) { throw URLError(.timedOut) }
            return try answer(url, body)
        }
        private func answer(_ url: URL, _ data: Data) throws -> (URL, URLResponse) {
            let tmp = dir.appendingPathComponent("\(UUID().uuidString).tmp")
            try data.write(to: tmp)
            guard let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { throw URLError(.unknown) }
            return (tmp, r)
        }
    }

    private var root: URL!, packs: URL!, incoming: URL!, host: Host!, library: ChartLibrary!
    private var defaults: UserDefaults!, suite = ""

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("keep-\(UUID().uuidString)")
        packs = root.appendingPathComponent("charts"); incoming = root.appendingPathComponent("incoming")
        for d in [packs, incoming] { try FileManager.default.createDirectory(at: try XCTUnwrap(d), withIntermediateDirectories: true) }
        host = Host(body: try Self.pack(at: root.appendingPathComponent("made.mbtiles")), dir: incoming)
        suite = "keep-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        library = launch()
    }

    override func tearDown() async throws {
        host.held = []; library.cancelBulkDownload()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: helpers

    /// The app starting: a new library over the same folder and the same saved settings.
    private func launch() -> ChartLibrary {
        let host = self.host!
        return ChartLibrary(folder: packs, defaults: defaults, network: NetworkActivity(), policy: { _ in host.verdict },
                            freeSpace: { _ in host.free }, retryDelay: 0, transport: { try await host.get($0) })
    }

    static func pack(at url: URL) throws -> Data {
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
        let iso = DataProvenance.iso(Date().addingTimeInterval(Double(offset) * 86_400)), p = iso.split(separator: "-")
        return ("\(p[1])-\(p[2])-\(p[0])", iso)
    }
    private var now: String { day(-10).name }
    private var old: String { day(-66).name }

    /// Packs two degrees wide, six apart, from 106W, all at 40N.
    private func json(_ cycle: String, _ ids: [String] = ["A", "B", "C"], low: [String] = [], next: (name: String, iso: String)? = nil) -> Data {
        func list(_ ids: [String], _ kind: String, _ dir: String, _ c: String) -> String {
            ids.enumerated().map { i, id in
                #"{"id":"\#(id)_\#(kind)","bounds":[\#(-106 + 6 * i),39,\#(-104 + 6 * i),41],"bytes":\#(host.body.count),"path":"c/\#(c)/\#(dir)/\#(id)_\#(kind).mbtiles"}"#
            }.joined(separator: ",")
        }
        func layers(_ c: String) -> String {
            #""sectional":[\#(list(ids, "SEC", "sectional", c))],"ifrLow":[\#(list(low, "LOW", "ifr", c))],"ifrHigh":[]"#
        }
        let staged = next.map { #","next":{"cycle":"\#($0.name)","effective":"\#($0.iso)",\#(layers($0.name))}"# } ?? ""
        return Data((#"{"cycle":"\#(cycle)",\#(layers(cycle))"# + staged + "}").utf8)
    }
    private func adopt(_ lib: ChartLibrary, _ data: Data) throws {
        lib.adoptServer(try JSONDecoder().decode(ChartCatalog.self, from: data), live: true)
    }
    private func save(_ id: String, _ cycle: String) throws { try host.body.write(to: packs.appendingPathComponent("\(id)-\(cycle).mbtiles")) }
    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: packs.path).filter { $0.hasSuffix(".mbtiles") }.sorted()
    }
    private func view(_ lon: Double) -> MKMapRect { ChartGeo.rect(around: Coord(lat: 40, lon: lon), radiusNM: 20) }
    private func entry(_ i: Int) throws -> ChartCatalog.Entry { try XCTUnwrap(library.catalog?.sectional[i]) }
    private func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), "timed out: \(what)")
    }
    private func finished() async { await until("the run ends") { !self.library.bulk.isRunning && self.library.bulk != .idle } }

    // MARK: a) kept until removed

    func testAPackThatOnlyPanningBroughtInIsKeptAndPreloadedForTheNextCycle() async throws {
        let next = day(20)
        try adopt(library, json(now, next: next))
        let store = ChartStore(library: library)
        await store.ensureVisible(view(-105), layer: .sectional)
        XCTAssertEqual(library.installedPackIDs(), ["A_SEC"])

        let policy = DownloadPolicy.shared, pre = policy.precacheNextCycle
        policy.precacheNextCycle = true
        defer { policy.precacheNextCycle = pre }
        await library.precacheNextCycle()
        await until("pre-loaded") { self.library.precache == .ready(cycle: next.name, packs: 1) }
        XCTAssertEqual(try files(), ["A_SEC-\(next.name).mbtiles", "A_SEC-\(now).mbtiles"].sorted())
    }

    func testAPrefetchNeverDeletesOtherPacksToStayUnderALimit() async throws {
        try adopt(library, json(now))
        // Two packs of 400 MB each: over the old 600 MB limit. Holes in the files, so no real space is used.
        for id in ["B_SEC", "C_SEC"] {
            try save(id, now)
            let f = try FileHandle(forWritingTo: packs.appendingPathComponent("\(id)-\(now).mbtiles"))
            try f.truncate(atOffset: 400 << 20); try f.close()
        }
        await library.prefetch(rects: [view(-105)], layers: [.sectional])
        XCTAssertEqual(try files().count, 3)
    }

    func testPacksFromAnEarlierBuildAreTakenInOnce() throws {
        try save("A_SEC", old); try save("B_SEC", old)
        defaults.set(["A_SEC"], forKey: "atc.pinnedCharts")
        try adopt(library, json(now))
        XCTAssertEqual(try files().count, 2, "B was never recorded, and is the only copy of that chart")
        XCTAssertEqual(library.installedPackIDs(), ["A_SEC", "B_SEC"])

        library.remove(try entry(1))
        try save("B_SEC", old)                                    // a file that could not be deleted, say
        let again = launch()
        try adopt(again, json(now))
        XCTAssertEqual(again.installedPackIDs(), ["A_SEC"], "removed stays removed")
    }

    func testAHeldPackIsRefreshedAtANewCycleByItself() async throws {
        try save("A_SEC", old)
        try adopt(library, json(now))
        await library.resumeDownloads()
        XCTAssertEqual(try files(), ["A_SEC-\(now).mbtiles"], "this cycle's copy, and the old one gone")
        XCTAssertEqual(host.asked, ["A_SEC"], "and nothing that was not asked for")
    }

    // MARK: b) never the only copy

    func testAnOldCopyGoesOnlyOnceTheNewOneIsSaved() async throws {
        let next = day(20).name
        for c in [old, now] { try save("A_SEC", c) }
        try save("B_SEC", old); try save("B_SEC", next)           // B: old, and one not yet in force
        defaults.set(["A_SEC", "B_SEC"], forKey: "atc.pinnedCharts")
        try adopt(library, json(now))
        XCTAssertEqual(try files(), ["A_SEC-\(now).mbtiles", "B_SEC-\(old).mbtiles", "B_SEC-\(next).mbtiles"].sorted())

        host.broken = ["B_SEC"]
        let none = await library.download(try entry(1))
        XCTAssertFalse(none)
        XCTAssertTrue(try files().contains("B_SEC-\(old).mbtiles"))
        host.broken = []
        let got = await library.download(try entry(1))
        XCTAssertTrue(got)
        XCTAssertEqual(try files(), ["A_SEC-\(now).mbtiles", "B_SEC-\(now).mbtiles", "B_SEC-\(next).mbtiles"].sorted())
    }

    func testRemovingAPackDuringItsDownloadReallyRemovesIt() async throws {
        try adopt(library, json(now))
        host.held = ["B_SEC"]
        library.startBulkDownload(layers: [.sectional])
        await until("B is on its way") { self.host.asked.contains("B_SEC") }
        library.remove(try entry(1))
        host.held = []
        await finished()
        XCTAssertEqual(library.bulk, .finished(added: 2))
        XCTAssertEqual(try files(), ["A_SEC-\(now).mbtiles", "C_SEC-\(now).mbtiles"])

        library = launch()
        try adopt(library, json(now))
        await library.resumeDownloads()
        XCTAssertEqual(try files().count, 2, "and it is not back at the next launch")
        library.removeAllCachedCharts()
        await library.resumeDownloads()
        XCTAssertEqual(try files(), [])
    }

    // MARK: c) a chart missing under the view

    func testAMissingChartInViewIsFetchedOnCellularAndTheRestOfTheRouteWaits() async throws {
        host.verdict = .needsWiFi
        try adopt(library, json(now))
        let store = ChartStore(library: library)
        await store.ensureVisible(view(-105), layer: .sectional)
        XCTAssertEqual(try files(), ["A_SEC-\(now).mbtiles"], "and it is kept")
        await store.setLayer(.sectional, routeRects: [view(-105), view(-99)])
        XCTAssertEqual(host.asked, ["A_SEC"], "the rest of the route obeys Wi-Fi only")
        await store.ensureVisible(view(-99), layer: .sectional)
        XCTAssertEqual(host.asked, ["A_SEC", "B_SEC"])

        await library.prefetch(rects: [view(-93)], layers: [.sectional])
        library.startBulkDownload(layers: [.sectional])
        await finished()
        XCTAssertEqual(host.asked, ["A_SEC", "B_SEC"], "near-me and bulk obey it too")
    }

    func testAChartThatFailedIsFetchedWhenTheConnectionReturns() async throws {
        host.broken = ["A_SEC"]; host.verdict = .needsWiFi
        try adopt(library, json(now))
        let store = ChartStore(library: library)
        await store.ensureVisible(view(-105), layer: .sectional)
        guard case .failed = store.phase else { return XCTFail("\(store.phase)") }
        host.broken = []
        library.connectionReturned()                              // the map has not moved
        await until("the chart is up") { store.phase == .ready }
    }

    // MARK: d) download all

    func testDownloadAllRetriesThenNamesWhatIsMissingAndFinishesAtTheNextLaunch() async throws {
        try adopt(library, json(now, low: ["A"]))
        host.broken = ["B_SEC"]
        library.startBulkDownload(layers: [.sectional, .ifrLow])
        await finished()
        XCTAssertEqual(library.bulk, .incomplete(missing: ["B_SEC"], why: nil))
        XCTAssertEqual(host.asked.filter { $0 == "B_SEC" }.count, 3, "tried again, but not for ever")
        XCTAssertEqual(host.asked.suffix(2), ["B_SEC", "B_SEC"], "after the others")

        host.broken = []; host.forget()
        library = launch()
        try adopt(library, json(now, ["A", "B", "C", "D"], low: ["A"]))     // the publisher has added one
        await library.resumeDownloads()
        XCTAssertEqual(host.asked, ["B_SEC", "D_SEC"])
        XCTAssertEqual(library.bulk, .finished(added: 2))
    }

    func testARequestSurvivesTheAppBeingKilledAtOnce() async throws {
        try adopt(library, json(now))
        host.held = ["A_SEC", "B_SEC", "C_SEC"]
        library.startBulkDownload(layers: [.sectional])
        let next = launch()                                       // before a single byte has arrived
        try adopt(next, json(now))
        XCTAssertEqual(next.askedLayers, [.sectional])
        XCTAssertEqual(next.installedPackIDs(), ["A_SEC", "B_SEC", "C_SEC"])
        host.held = []
    }

    func testARunWaitsForWiFiAndGoesOnWhenItReturns() async throws {
        try adopt(library, json(now))
        host.verdict = .needsWiFi
        library.startBulkDownload(layers: [.sectional])
        await finished()
        XCTAssertEqual(library.bulk, .incomplete(missing: ["A_SEC", "B_SEC", "C_SEC"], why: DownloadPolicy.Verdict.needsWiFi.explanation))
        host.verdict = .allowed
        library.connectionReturned()
        await until("all here") { self.library.bulk == .finished(added: 3) }

        library.removeAllCachedCharts(); host.verdict = .needsWiFi
        library.startBulkDownload(layers: [.sectional], allowMetered: true)
        await finished()
        XCTAssertEqual(library.bulk, .finished(added: 3), "the pilot agreed to use mobile data")
    }

    func testCancelHoldsUntilThePilotAsksAgain() async throws {
        try adopt(library, json(now))
        host.held = ["B_SEC"]
        library.startBulkDownload(layers: [.sectional])
        await until("B is on its way") { self.host.asked.contains("B_SEC") }
        library.cancelBulkDownload()
        host.held = []
        XCTAssertEqual(library.bulk, .idle)
        await library.resumeDownloads()
        library = launch()
        try adopt(library, json(now))
        await library.resumeDownloads()
        XCTAssertFalse(host.asked.contains("C_SEC"))
        XCTAssertTrue(library.stoppedByPilot)

        library.startBulkDownload(layers: [.sectional])
        await finished()
        XCTAssertFalse(library.stoppedByPilot)
        XCTAssertEqual(try files().count, 3)
    }

    /// Cancel stops this cycle's download. It must not leave the charts already here to expire later.
    func testAfterACancelTheNextCycleStillRefreshesWhatIsHere() async throws {
        try save("A_SEC", old)
        try adopt(library, json(old))
        host.held = ["B_SEC"]
        library.startBulkDownload(layers: [.sectional])
        await until("B is on its way") { !self.host.asked.isEmpty }
        library.cancelBulkDownload()
        host.broken = ["B_SEC"]; host.held = []
        try adopt(library, json(now))
        await library.resumeDownloads()
        XCTAssertEqual(try files(), ["A_SEC-\(now).mbtiles"])
    }

    func testNotEnoughSpaceIsSaidBeforeAnythingIsDownloaded() async throws {
        try adopt(library, json(now))
        host.free = ChartLibrary.precacheReserveBytes
        library.startBulkDownload(layers: [.sectional])
        await finished()
        guard case .incomplete(let missing, let why) = library.bulk else { return XCTFail("\(library.bulk)") }
        XCTAssertEqual(missing.count, 3)
        XCTAssertTrue(why?.contains("Not enough space") == true, why ?? "nil")
        XCTAssertEqual(host.asked, [])
    }

    func testRefreshingDoesNotNeedRoomForTwoFullSets() throws {
        for id in ["A_SEC", "B_SEC", "C_SEC"] { try save(id, old) }
        try adopt(library, json(now))
        let all = try XCTUnwrap(library.catalog?.sectional)
        XCTAssertEqual(library.spaceNeeded(all), host.body.count, "each old copy makes room for the next pack")
        library.removeAllCachedCharts()
        XCTAssertEqual(library.spaceNeeded(all), 3 * host.body.count)
    }

    func testAnAskMadeDuringARunJoinsIt() async throws {
        try adopt(library, json(now, low: ["A"]))
        host.held = ["A_SEC"]
        library.get(["A_SEC"], ask: .automatic)
        await until("under way") { self.host.asked == ["A_SEC"] }
        library.startBulkDownload(layers: [.ifrLow])
        host.held = []
        await finished()
        XCTAssertEqual(library.bulk, .finished(added: 2))
    }

    /// The flight's few charts are being fetched when the launch asks for the rest of what was wanted.
    func testAnUnfinishedRequestIsTakenUpByTheRunUnderWay() async throws {
        defaults.set([ChartLayer.sectional.rawValue], forKey: "atc.chartLayersWanted")
        try adopt(library, json(now))
        host.held = ["A_SEC"]
        library.get(["A_SEC"], ask: .automatic)
        await until("under way") { self.host.asked == ["A_SEC"] }
        let launch = Task { await library.resumeDownloads() }
        try? await Task.sleep(nanoseconds: 100_000_000)
        host.held = []
        await launch.value
        XCTAssertEqual(try files().count, 3)
        XCTAssertEqual(library.bulk, .finished(added: 3))
    }

    /// This clock says the next cycle is in force. The server's list still has the old one as current.
    func testAWrongClockDoesNotDeleteChartsWhenTheServersListComesIn() async throws {
        let next = day(-2)
        for c in [old, next.name] { try save("A_SEC", c) }
        host.list = json(old, next: next)
        library.adoptServer(try JSONDecoder().decode(ChartCatalog.self, from: XCTUnwrap(host.list)), live: false)
        XCTAssertEqual(library.cycle, next.name)
        await library.resumeDownloads()
        XCTAssertTrue(library.serverHasCharts, "the server's own list is in use")
        XCTAssertEqual(try files(), ["A_SEC-\(next.name).mbtiles", "A_SEC-\(old).mbtiles"].sorted())
    }

    func testAPackRemovedDuringThePreloadDoesNotComeBack() async throws {
        let policy = DownloadPolicy.shared, pre = policy.precacheNextCycle, next = day(20)
        policy.precacheNextCycle = true
        defer { policy.precacheNextCycle = pre }
        for id in ["A_SEC", "B_SEC", "C_SEC"] { try save(id, now) }
        try adopt(library, json(now, next: next))
        host.held = ["A_SEC"]
        await library.precacheNextCycle()
        await until("A is on its way") { self.host.asked == ["A_SEC"] }
        library.remove(try entry(2))
        host.held = []
        await until("pre-loaded") { self.library.precache == .ready(cycle: next.name, packs: 2) }
        XCTAssertFalse(try files().contains { $0.hasPrefix("C_SEC") })
        XCTAssertEqual(library.installedPackIDs(), ["A_SEC", "B_SEC"])
    }

    func testCancellingASmallDownloadKeepsAnEarlierRequestForOthers() async throws {
        defaults.set([ChartLayer.sectional.rawValue], forKey: "atc.chartLayersWanted")
        try adopt(library, json(now, low: ["A"]))
        host.held = ["A_LOW", "A_SEC"]
        library.get(["A_LOW", "A_SEC"], ask: .automatic)
        await until("under way") { !self.host.asked.isEmpty }
        library.cancelBulkDownload()
        host.held = []
        XCTAssertEqual(library.installedPackIDs(), ["B_SEC", "C_SEC"], "only what this download was getting is forgotten")
        host.forget()
        await library.resumeDownloads()
        XCTAssertEqual(host.asked, [], "and nothing starts again by itself")
        library.liftStop()
        await library.resumeDownloads()
        XCTAssertEqual(host.asked, ["B_SEC", "C_SEC"])
    }

    func testWhatThePilotAskedForIsNotHeldBackByTheRestNotFitting() async throws {
        try adopt(library, json(now, low: ["A"]))
        host.free = ChartLibrary.precacheReserveBytes + Int64(host.body.count) + 1
        library.get(["A_LOW"], ask: .pilot)
        library.get(["A_SEC", "B_SEC", "C_SEC"], ask: .automatic)
        await finished()
        XCTAssertEqual(host.asked, ["A_LOW"])
    }

    func testOnlyWhatIsTriedAgainByItselfIsSaidToBe() async throws {
        try adopt(library, json(now))
        host.held = ["A_SEC"]; host.broken = ["B_SEC"]
        library.get(["A_SEC", "B_SEC"], ask: .pilot)
        await until("A is on its way") { self.library.network.jobs.contains { $0.state == .running } }
        library.network.cancel(try XCTUnwrap(library.network.jobs.first { $0.state == .running }).id)
        await finished()
        XCTAssertFalse(library.comesByItself(["A_SEC"]), "stopped by the pilot")
        XCTAssertTrue(library.comesByItself(["B_SEC"]))
        XCTAssertFalse(library.comesByItself(["C_SEC"]), "nobody asked for it")
        XCTAssertTrue(library.comesByItself(["C_SEC"], packing: true))
        XCTAssertFalse(DownloadsView.nextTry(0, of: 1).contains("by themselves"))
        XCTAssertTrue(DownloadsView.nextTry(1, of: 2).hasPrefix("Not all"))
        XCTAssertTrue(DownloadsView.nextTry(2, of: 2).contains("by themselves"))
        library.cancelBulkDownload()
        XCTAssertFalse(library.comesByItself(["B_SEC"], packing: true), "cancelled")
    }

    // MARK: e) what an area needs

    func testCoverageTellsCurrentFromOlderFromMissing() throws {
        let c = try JSONDecoder().decode(ChartCatalog.self, from: json(now, ["A", "B", "C", "D"]))
        let names = ["A_SEC-\(now).mbtiles", "A_SEC-\(old).mbtiles", "B_SEC-\(old).mbtiles", "C_SEC-\(day(20).name).mbtiles", "catalog.json"]
        let all = ChartCoverage(needed: ChartCoverage.needed(c.sectional, over: nil), onDisk: names, cycle: now)
        XCTAssertEqual(all.current.map(\.id), ["A_SEC"])
        XCTAssertEqual(all.older.map(\.id), ["B_SEC"])
        XCTAssertEqual(all.missing.map(\.id), ["C_SEC", "D_SEC"], "a pack not yet in force is no chart for today")
        XCTAssertEqual(all.needed, 4)
        XCTAssertEqual(all.bytesToGet, 3 * host.body.count)
        XCTAssertFalse(all.isComplete)
        XCTAssertEqual(ChartCoverage.needed(c.sectional, over: [view(-105), view(-105), view(-93)]).map(\.id), ["A_SEC", "C_SEC"])
        XCTAssertEqual(ChartCoverage.needed(c.sectional, over: []), [])
    }

    func testTheLibraryAnswersForAnAreaAndForTheCountry() throws {
        XCTAssertNil(library.coverage(layers: [.sectional]), "no list yet is not 'nothing needed'")
        try save("A_SEC", now)
        try adopt(library, json(now, low: ["A"]))
        let here = try XCTUnwrap(library.coverage(of: [view(-105)], layers: [.sectional, .ifrLow]))
        XCTAssertEqual(here.current.map(\.id), ["A_SEC"]); XCTAssertEqual(here.missing.map(\.id), ["A_LOW"])
        XCTAssertEqual(library.coverage(layers: [.sectional, .ifrLow])?.needed, 4)
    }
}
