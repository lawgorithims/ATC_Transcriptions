import XCTest
import SQLite3
@testable import ATCTranscribe

/// Procedures and airports published again within their cycle. The file on the server has the same dates as the one
/// here, so only its hash, and the publisher's count of corrections, tell them apart.
@MainActor
final class NavCorrectionTests: XCTestCase {
    private var tmp: URL!, served: [String: Data] = [:]
    private var library: NavDataLibrary!

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("navfix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        reset()
        library = NavDataLibrary(fetch: { [weak self] url, _, _ in
            try await self?.answer(url) ?? { throw URLError(.cancelled) }()
        })
    }

    override func tearDown() async throws {
        reset()
        NavDataUpdate.pruneSuperseded()
        try? FileManager.default.removeItem(at: tmp)
        CIFP.reopenForTests(); AirportData.reopenForTests(); Airways.reopenForTests(); Procedures.reloadForTests()
    }

    private func reset() {
        for d in NavDataUpdate.Dataset.allCases { NavDataUpdate.revertToBundled(d); NavDataUpdate.removeStaged(d) }
    }

    // MARK: helpers

    private func answer(_ url: URL) throws -> (URL, URLResponse) {
        guard let data = served[url.lastPathComponent] else { throw URLError(.timedOut) }
        let f = tmp.appendingPathComponent(UUID().uuidString)
        try data.write(to: f)
        return (f, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    private func iso(_ days: Int) -> String { DataProvenance.iso(Date().addingTimeInterval(Double(days) * 86_400)) }

    /// An airport database of cycle 2699. `name` is what a correction changes.
    private func make(_ name: String, from day: Int = -1) throws -> URL {
        let url = tmp.appendingPathComponent("\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            create table meta(key text primary key, value text);
            create table airport(n text); create table runway_end(n int); create table frequency(n int);
            insert into meta values('cycle','2699'),('effective','\(iso(day))');
            insert into airport values('\(name)'); insert into runway_end values(1); insert into frequency values(1);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        return url
    }

    /// Put `file` on the server, live or staged.
    private func publish(_ file: URL, effective: String? = nil, revision: Int? = nil, staged: Bool = false) async throws {
        served["apt.sqlite"] = try Data(contentsOf: file)
        let sha = try XCTUnwrap(NavDataLibrary.sha256(of: file)), eff = effective ?? iso(staged ? 5 : -1)
        let count = revision.map { #","revision":\#($0)"# } ?? ""
        let e = #"{"dataset":"apt","cycle":"2699","effective":"\#(eff)","expires":"","bytes":1,"sha256":"\#(sha)","path":"apt.sqlite"\#(count)}"#
        let json = staged ? #"{"schema":1,"datasets":{},"next":{"apt":\#(e)}}"# : #"{"schema":1,"datasets":{"apt":\#(e)}}"#
        await library.adopt(try JSONDecoder().decode(NavDataLibrary.Catalog.self, from: Data(json.utf8)))
    }
    private var offered: [String] { library.available().map(\.dataset.rawValue) }
    private var inUse: URL { get throws { try XCTUnwrap(NavDataUpdate.activeURL(.apt)) } }
    private func update() async {
        library.update(.apt, allowMetered: true)
        for _ in 0..<500 {
            switch library.states["apt"] {
            case .installed, .failed: return
            default: try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        XCTFail("the update never ended")
    }

    // MARK: in use

    func testACorrectionIsOfferedOnceAndTheOneInUseIsNotTouched() async throws {
        try await publish(try make("bad"))
        XCTAssertEqual(offered, ["apt"])
        await update()
        XCTAssertEqual(library.states["apt"], .installed(cycle: "2699"))
        XCTAssertEqual(offered, [], "what was just installed is not offered again")
        let old = try inUse

        try await publish(try make("good"))
        XCTAssertEqual(offered, ["apt"], "the same cycle and dates, and another file")
        await update()
        XCTAssertEqual(offered, [])
        XCTAssertNotEqual(try inUse, old)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path), "a reader may have it open until the next launch")
        XCTAssertEqual(NavDataLibrary.sha256(of: try inUse), library.catalog?.datasets["apt"]?.sha256)

        let again = NavDataLibrary(fetch: { _, _, _ in throw URLError(.cancelled) })      // the next launch
        await again.adopt(try XCTUnwrap(library.catalog))
        XCTAssertTrue(again.available().isEmpty)
    }

    func testACorrectionThatDoesNotCheckOutChangesNothing() async throws {
        try await publish(try make("bad"))
        await update()
        let old = try inUse
        try await publish(try make("good"))
        served["apt.sqlite"] = Data("cut short".utf8)
        await update()
        guard case .failed = library.states["apt"] else { return XCTFail("\(String(describing: library.states["apt"]))") }
        XCTAssertEqual(try inUse, old)
        XCTAssertEqual(offered, ["apt"], "and it can be tried again")
    }

    /// The copy in the app, or one built here, can differ from the server's with nothing wrong in either. Today's list
    /// has a hash and no count, and must offer nothing for them.
    func testACopyWithNoRecordIsComparedOnlyAfterACorrection() async throws {
        let mine = try make("built here")
        XCTAssertNil(NavDataUpdate.install(from: mine, as: .apt))
        try await publish(try make("from the server"))
        XCTAssertEqual(offered, [])
        try await publish(try make("from the server"), revision: 0)
        XCTAssertEqual(offered, [])
        try await publish(mine, revision: 1)
        XCTAssertEqual(offered, [], "it is the corrected file")
        try await publish(try make("corrected"), revision: 1)
        XCTAssertEqual(offered, ["apt"])
        await update()
        XCTAssertEqual(offered, [])
    }

    func testTheCopyInTheAppIsOfferedACorrection() async throws {
        let bundled = try XCTUnwrap(NavDataUpdate.Dataset.apt.bundledURL)
        let from = try XCTUnwrap(NavDataUpdate.meta(bundled)["effective"])
        try await publish(try make("other"), effective: from)
        XCTAssertEqual(offered, [])
        try await publish(try make("other"), effective: from, revision: 1)
        XCTAssertEqual(offered, ["apt"])
        try await publish(bundled, effective: from, revision: 1)
        XCTAssertEqual(offered, [], "this app was built with the corrected data")
    }

    // MARK: waiting for its date

    func testAStagedCorrectionReplacesTheOneWaiting() async throws {
        let policy = DownloadPolicy.shared, pre = policy.precacheNextCycle
        policy.precacheNextCycle = true
        defer { policy.precacheNextCycle = pre }
        let bad = try make("bad", from: 5), good = try make("good", from: 5)
        try await publish(bad, staged: true)
        try NavDataUpdate.park(bad, as: .apt, cycle: "2699", sha256: try XCTUnwrap(library.catalog?.next?["apt"]?.sha256))
        XCTAssertTrue(library.stageable().isEmpty, "already waiting")

        try await publish(good, staged: true)
        XCTAssertEqual(library.stageable().map(\.dataset), [.apt])
        try NavDataUpdate.park(good, as: .apt, cycle: "2699", sha256: try XCTUnwrap(library.catalog?.next?["apt"]?.sha256))
        XCTAssertTrue(library.stageable().isEmpty)
        let waiting = try FileManager.default.contentsOfDirectory(atPath: NavDataUpdate.stagedDirectory.path).filter { $0.hasPrefix("apt-") }
        XCTAssertEqual(waiting, ["apt-2699.sqlite"])

        // On its day it goes in with its record, so it is not offered straight back.
        let day = Date().addingTimeInterval(6 * 86_400), sha = try XCTUnwrap(library.catalog?.next?["apt"]?.sha256)
        XCTAssertEqual(NavDataUpdate.activateStagedIfDue(asOf: day), [.apt])
        XCTAssertEqual(NavDataUpdate.serverSHA(try XCTUnwrap(NavDataUpdate.installedURL(.apt))), sha)
    }

    /// Staged by an earlier build, which kept no record. Everything staged came from the server, so its own hash decides.
    func testAStagedCopyWithNoRecordIsCompared() async throws {
        let mine = try make("mine", from: 5)
        try FileManager.default.createDirectory(at: NavDataUpdate.stagedDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: mine, to: NavDataUpdate.stagedURL(.apt, cycle: "2699"))
        try await publish(mine, staged: true)
        XCTAssertTrue(library.stageable().isEmpty)
        try await publish(try make("corrected", from: 5), staged: true)
        XCTAssertEqual(library.stageable().count, 1)
    }
}
