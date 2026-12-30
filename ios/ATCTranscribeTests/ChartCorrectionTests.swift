import XCTest
import MapKit
import CryptoKit
import SQLite3
@testable import ATCTranscribe

/// A chart published again within its cycle: offered once, fetched by the owner's rules, and never at the cost of the
/// one already here. And a server list with no hashes, which is the one hosted now, changes nothing at all.
@MainActor
final class ChartCorrectionTests: XCTestCase {
    /// Stands in for the chart server: a file for each path, and a list.
    final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var _files: [String: Data] = [:], _asked: [String] = [], _list: Data?, _verdict = DownloadPolicy.Verdict.allowed
        private var _held = false
        let dir: URL
        init(dir: URL) { self.dir = dir }
        private func with<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
        var files: [String: Data] { get { with { _files } } set { with { _files = newValue } } }
        var list: Data? { get { with { _list } } set { with { _list = newValue } } }
        var verdict: DownloadPolicy.Verdict { get { with { _verdict } } set { with { _verdict = newValue } } }
        var held: Bool { get { with { _held } } set { with { _held = newValue } } }
        var asked: [String] { with { _asked } }

        func get(_ url: URL) async throws -> (URL, URLResponse) {
            let path = url.absoluteString.replacingOccurrences(of: ChartCatalog.base + "/", with: "")
            if path != "index.json" { with { _asked.append(path) } }
            for _ in 0..<500 where held && path != "index.json" { try await Task.sleep(nanoseconds: 10_000_000) }
            guard let data = path == "index.json" ? list : files[path] else { throw URLError(.timedOut) }
            let tmp = dir.appendingPathComponent("\(UUID().uuidString).tmp")
            try data.write(to: tmp)
            guard let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { throw URLError(.unknown) }
            return (tmp, r)
        }
    }

    private var root: URL!, packs: URL!, host: Host!, library: ChartLibrary!, defaults: UserDefaults!, suite = ""
    /// The first and the corrected chart: sound packs of the same size.
    private var bad = Data(), good = Data()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fix-\(UUID().uuidString)")
        packs = root.appendingPathComponent("charts")
        let incoming = root.appendingPathComponent("incoming")
        for d in [try XCTUnwrap(packs), incoming] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        bad = try pack(1); good = try pack(2)
        XCTAssertEqual(bad.count, good.count, "precondition: the size says nothing")
        host = Host(dir: incoming)
        suite = "fix-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        library = launch()
    }

    override func tearDown() async throws {
        host.held = false; library.cancelBulkDownload(); library.cancelPrecache()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: helpers

    private func launch() -> ChartLibrary {
        let host = self.host!
        return ChartLibrary(folder: packs, defaults: defaults, network: NetworkActivity(), policy: { _ in host.verdict },
                            freeSpace: { _ in nil }, retryDelay: 0, transport: { try await host.get($0) })
    }

    /// `mark` is its one tile, so that a test can read which chart it is looking at.
    private func pack(_ mark: Int, builtHere: Bool = false) throws -> Data {
        let url = root.appendingPathComponent("made-\(mark)-\(builtHere).mbtiles")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            create table metadata(name text, value text);
            create table tiles(zoom_level int, tile_column int, tile_row int, tile_data blob);
            insert into metadata values('minzoom','5'),('maxzoom','11'),('bounds','-106,39,-104,41'),('built_by','\(builtHere ? "device" : "server")');
            insert into tiles values(5,6,19,x'0\(mark)');
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        return try Data(contentsOf: url)
    }
    private func tile(_ r: MBTilesReader?) -> Data? { r?.tileData(z: 5, x: 6, y: 12) }
    private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    private func day(_ offset: Int) -> (name: String, iso: String) {
        let iso = DataProvenance.iso(Date().addingTimeInterval(Double(offset) * 86_400)), p = iso.split(separator: "-")
        return ("\(p[1])-\(p[2])-\(p[0])", iso)
    }
    private var now: String { day(-10).name }
    private var next: (name: String, iso: String) { day(20) }

    /// A list of two packs, A over the view and B away from it, with `body` hosted for A. A corrected pack has a path of
    /// its own, as `publish_packs.py` gives it.
    private func list(_ body: Data, hashes: Bool = true, staged: Data? = nil) -> Data {
        func layer(_ cycle: String, _ a: Data) -> String {
            let rows = [("A_SEC", -106, a), ("B_SEC", -90, bad)].map { id, west, d -> String in
                let path = "c/\(cycle)/\(sha(d).prefix(12))/sectional/\(id).mbtiles"
                host.files[path] = d
                let hash = hashes ? #","sha256":"\#(sha(d))""# : ""
                return #"{"id":"\#(id)","bounds":[\#(west),39,\#(west + 2),41],"bytes":\#(d.count),"path":"\#(path)"\#(hash)}"#
            }
            return #""sectional":[\#(rows.joined(separator: ","))],"ifrLow":[],"ifrHigh":[]"#
        }
        let block = staged.map { #","next":{"cycle":"\#(next.name)","effective":"\#(next.iso)",\#(layer(next.name, $0))}"# } ?? ""
        return Data((#"{"cycle":"\#(now)",\#(layer(now, body))"# + block + "}").utf8)
    }
    private func adopt(_ data: Data) async throws {
        host.list = data
        library.adoptServer(try JSONDecoder().decode(ChartCatalog.self, from: data), live: true)
        await library.identifyPacks()
    }
    private func a(_ lib: ChartLibrary? = nil) throws -> ChartCatalog.Entry { try XCTUnwrap((lib ?? library).catalog?.sectional.first) }
    private func onDisk() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: packs.path).filter { $0.hasSuffix(".mbtiles") }.sorted()
    }
    /// Which chart the map would open.
    private func shown() throws -> Data? {
        let e = try a()
        return tile(library.readableURL(e).flatMap { MBTilesReader(path: $0.path) })
    }
    private func save(_ d: Data, _ cycle: String) throws { try d.write(to: packs.appendingPathComponent("A_SEC-\(cycle).mbtiles")) }
    private func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), "timed out: \(what)")
    }
    private let view = ChartGeo.rect(around: Coord(lat: 40, lon: -105), radiusNM: 20)

    // MARK: the correction

    func testACorrectedPackIsOfferedOnceAndThenIsNot() async throws {
        try await adopt(list(bad))
        let first = await library.download(try a())
        XCTAssertTrue(first)
        XCTAssertEqual(library.correctedPackIDs(), [])

        try await adopt(list(good))
        XCTAssertEqual(library.correctedPackIDs(), ["A_SEC"])
        XCTAssertFalse(library.isCached(try a()))
        XCTAssertTrue(library.updatablePackIDs().contains("A_SEC"))
        XCTAssertEqual(library.stalePackCount, 0, "it is not from an older cycle")
        XCTAssertEqual(try shown(), Data([1]), "the one here stays on the map meanwhile")

        let went = await library.updateInstalledPacks(library.correctedPackIDs())
        XCTAssertTrue(went)
        await until("the run ends") { !self.library.bulk.isRunning && self.library.bulk != .idle }
        XCTAssertEqual(try shown(), Data([2]))
        XCTAssertEqual(try onDisk().count, 1, "and the old file is gone")
        XCTAssertEqual(library.correctedPackIDs(), [])

        let asked = host.asked.count
        library = launch()                                        // and it is still known after a restart
        try await adopt(list(good))
        await library.resumeDownloads()
        XCTAssertEqual(host.asked.count, asked, "downloaded again: \(host.asked)")
    }

    /// The last copy is never given up for one that has not arrived, or is not what the list says.
    func testTheChartHereStaysUntilASoundReplacementIsSaved() async throws {
        try await adopt(list(bad))
        await library.download(try a())
        try await adopt(list(good))
        let path = try a().path
        for wrong in [nil, Data("<html>sign in</html>".utf8), good.prefix(good.count - 512), try pack(3)] {
            host.files[path] = wrong
            let got = await library.download(try a())
            XCTAssertFalse(got)
            XCTAssertEqual(try shown(), Data([1]))
            XCTAssertEqual(library.correctedPackIDs(), ["A_SEC"], "and it is still to be had")
        }
        host.files[path] = good
        let got = await library.download(try a())
        XCTAssertTrue(got)
        XCTAssertEqual(try shown(), Data([2]))
    }

    func testAnOpenMapMovesToTheCorrectedChartByItself() async throws {
        try await adopt(list(bad))
        let store = ChartStore(library: library)
        await store.ensureVisible(view, layer: .sectional)
        XCTAssertEqual(tile(store.readers.first), Data([1]))
        try await adopt(list(good))
        let asked = host.asked.count
        await store.ensureVisible(view, layer: .sectional)
        XCTAssertEqual(host.asked.count, asked, "looking at a chart that is here downloads nothing, on any connection")
        await library.resumeDownloads()
        await until("the map changes") { self.tile(store.readers.first) == Data([2]) }
        XCTAssertEqual(store.readers.count, 1)
    }

    func testItComesByItselfOnlyWhenTheSettingsAllow() async throws {
        try await adopt(list(bad))
        await library.download(try a())
        let asked = host.asked.count
        host.verdict = .needsWiFi
        try await adopt(list(good))
        await library.resumeDownloads()
        await library.prefetch(rects: [view], layers: [.sectional])
        let went = await library.updateInstalledPacks(["A_SEC"])
        XCTAssertFalse(went)
        XCTAssertEqual(host.asked.count, asked)
        host.verdict = .allowed
        await library.resumeDownloads()
        XCTAssertEqual(host.asked.count, asked + 1)
        XCTAssertEqual(try shown(), Data([2]))
    }

    func testAPreloadedPackIsCorrectedToo() async throws {
        let policy = DownloadPolicy.shared, pre = policy.precacheNextCycle
        policy.precacheNextCycle = true
        defer { policy.precacheNextCycle = pre }
        defaults.set(["A_SEC"], forKey: "atc.pinnedCharts")
        for (body, mark) in [(bad, 1), (good, 2)] {
            try await adopt(list(bad, staged: body))
            await library.precacheNextCycle()
            // The second time it says ready from the first until its run starts, so the file itself is waited for.
            func saved() -> [String] { ((try? onDisk()) ?? []).filter { ChartLibrary.packCycle($0) == next.name } }
            func shows() -> Data? { saved().first.flatMap { tile(MBTilesReader(path: packs.appendingPathComponent($0).path)) } }
            await until("chart \(mark) is pre-loaded") { shows() == Data([UInt8(mark)]) && saved().count == 1 }
            await until("the run ends") { self.library.precache == .ready(cycle: self.next.name, packs: 1) }
        }
    }

    // MARK: no hashes, or no record: nothing changes

    func testAListWithNoHashesChangesNothing() async throws {
        try await adopt(list(bad, hashes: false))
        await library.download(try a())
        XCTAssertEqual(try onDisk(), ["A_SEC-\(now).mbtiles"], "saved under the name it always had")
        try await adopt(list(good, hashes: false))
        XCTAssertTrue(library.isCached(try a()))
        XCTAssertEqual(library.correctedPackIDs(), [])
        await library.resumeDownloads()
        XCTAssertEqual(host.asked.count, 1)
    }

    /// Every iPad on the day the list first carries hashes: packs with no record. They are read, not downloaded.
    func testAHashThatNewlyAppearsDownloadsOnlyWhatDiffers() async throws {
        try save(bad, now)
        try bad.write(to: packs.appendingPathComponent("B_SEC-\(now).mbtiles"))
        host.list = list(good)
        library.adoptServer(try JSONDecoder().decode(ChartCatalog.self, from: try XCTUnwrap(host.list)), live: true)
        XCTAssertTrue(library.isCached(try a()), "not yet looked at is not a reason to download")
        await library.identifyPacks()
        XCTAssertEqual(library.correctedPackIDs(), ["A_SEC"], "B is the very file the list has")
        await library.resumeDownloads()
        XCTAssertEqual(host.asked.count, 1, "\(host.asked)")
        XCTAssertEqual(try shown(), Data([2]))
        XCTAssertTrue(try onDisk().contains("B_SEC-\(now).mbtiles"))
    }

    func testAPackBuiltOnThisDeviceIsNotTakenForAnOldOne() async throws {
        try save(try pack(1, builtHere: true), now)
        try await adopt(list(good))
        XCTAssertEqual(library.correctedPackIDs(), [])
        XCTAssertTrue(library.isCached(try a()))
    }

    /// A name can be used again by another file, which must not be taken for the first.
    func testAPackRemovedAndDownloadedAgainIsLookedAtAgain() async throws {
        try save(bad, now)
        try await adopt(list(bad))
        library.remove(try a())
        try await adopt(list(good, hashes: false))
        await library.download(try a())
        try await adopt(list(good))
        XCTAssertEqual(library.correctedPackIDs(), [])
    }

    func testAHashThatCannotBeReadIsNoHashAndTheListStillCounts() throws {
        for junk in [#""xyz""#, "17", "null", #""\#(String(repeating: "g", count: 64))""#] {
            let e = try JSONDecoder().decode(ChartCatalog.Entry.self, from: Data(
                #"{"id":"A_SEC","bounds":[0,0,1,1],"bytes":5,"path":"sectional/A_SEC.mbtiles","sha256":\#(junk)}"#.utf8))
            XCTAssertNil(e.sha256, junk)
            XCTAssertEqual(e.bytes, 5)
        }
    }

    // MARK: names, the flight, and room

    func testANameWithAHashStillGivesItsPackAndCycle() {
        let tag = ChartPackFile.tag(String(repeating: "AB", count: 32))
        XCTAssertEqual(tag, "abababababab")
        let name = ChartPackFile.name("New_York_SEC", cycle: "10-29-2026", tag: tag)
        XCTAssertEqual(name, "New_York_SEC-10-29-2026.rabababababab.mbtiles")
        XCTAssertEqual(ChartLibrary.packID(name), "New_York_SEC")
        XCTAssertEqual(ChartLibrary.packCycle(name), "10-29-2026")
        XCTAssertEqual(ChartPackFile.split(name).tag, tag)
        XCTAssertTrue(ChartLibrary.isOlder(name, than: "12-24-2026"))
        XCTAssertNil(ChartPackFile.split("New_York_SEC-10-29-2026.mbtiles").tag)
        XCTAssertNil(ChartLibrary.packID("New_York_SEC-10-29-2026.rabc.mbtiles"))
        XCTAssertEqual(ChartLibrary.superseded(["A_SEC-10-29-2026.mbtiles", "A_SEC-12-24-2026.rabababababab.mbtiles"], by: "12-24-2026"),
                       ["A_SEC-10-29-2026.mbtiles"])
    }

    func testAFlightIsNotPackedUntilItHasTheCorrectedChart() async throws {
        try await adopt(list(bad))
        await library.download(try a())
        try await adopt(list(good))
        let all = try XCTUnwrap(library.coverage(of: [view], layers: [.sectional]))
        XCTAssertEqual(all.corrected.map(\.id), ["A_SEC"])
        XCTAssertEqual(all.toGet.map(\.id), ["A_SEC"])
        XCTAssertEqual([all.current.count, all.older.count, all.missing.count, all.absent.count, all.needed], [0, 0, 0, 0, 1])
        let s = FlightPackStatus(charts: all, chartDates: .unknown, plates: .init(), plateDates: .unknown)
        XCTAssertFalse(s.isPacked)
        XCTAssertEqual(FlightPackNotice.make(s, inFlight: false)?.headline, "1 chart for this flight has been corrected")

        let bag = PlateBag(fetch: { _ in nil })
        let packer = FlightPacker(library: library, bag: bag, defaults: defaults,
                                  hooks: .init(can: { $0 == .vfrCharts }, plates: { _ in .init() }, settle: 0, quiet: 0))
        packer.planChanged(FlightPlan(route: ["40,-105.5", "40,-105.2"]))
        await until("packed") { packer.status?.isPacked == true }
        XCTAssertEqual(try shown(), Data([2]))
    }

    /// The old copy goes when the new one is saved, so an update asks for the room of one pack, not of two sets.
    func testACorrectionNeedsRoomForItselfOnly() async throws {
        try await adopt(list(bad))
        await library.download(try a())
        try await adopt(list(good))
        XCTAssertEqual(library.spaceNeeded([try a()]), good.count)
        let offer = await FullChartOffer.current(library, can: { $0 == .vfrCharts })
        XCTAssertEqual(offer?.packs ?? 1, 1, "a chart that is here is not offered as one that is not")
    }
}
