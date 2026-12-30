import XCTest
import SQLite3
@testable import ATCTranscribe

/// A correction to the nav data in use, on a device that also holds a pre-loaded cycle.
@MainActor
final class NavCorrectionAndPreloadTests: XCTestCase {
    private var tmp: URL!

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("navrow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        reset()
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

    /// An airport database whose cycle starts `day` days from now.
    private func make(_ name: String, cycle: String, from day: Int) throws -> URL {
        let url = tmp.appendingPathComponent("\(UUID().uuidString).sqlite")
        let from = DataProvenance.iso(Date().addingTimeInterval(Double(day) * 86_400))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            create table meta(key text primary key, value text);
            create table airport(n text); create table runway_end(n int); create table frequency(n int);
            insert into meta values('cycle','\(cycle)'),('effective','\(from)');
            insert into airport values('\(name)'); insert into runway_end values(1); insert into frequency values(1);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        return url
    }
    private func sha(_ url: URL) throws -> String { try XCTUnwrap(NavDataLibrary.sha256(of: url)) }
    private func installed() throws -> String { try sha(try XCTUnwrap(NavDataUpdate.installedURL(.apt))) }

    /// Pre-loaded, then its day came with the app open, and the pilot took the corrected copy.
    func testALeftoverPreloadDoesNotUndoTheCorrection() throws {
        let day = Date().addingTimeInterval(6 * 86_400)
        let first = try make("first", cycle: "2699", from: 5), corrected = try make("corrected", cycle: "2699", from: 5)
        let want = try sha(corrected)
        try NavDataUpdate.park(first, as: .apt, cycle: "2699", sha256: try sha(first))
        XCTAssertNil(NavDataUpdate.install(from: corrected, as: .apt, asOf: day, serverSHA: want))

        XCTAssertEqual(NavDataUpdate.activateStagedIfDue(asOf: day), [], "the next launch")
        XCTAssertEqual(try installed(), want)
        XCTAssertNil(NavDataUpdate.stagedFile(.apt), "and it does not wait to do it later")
    }

    func testAPreloadOfALaterCycleStillStartsOnItsDay() throws {
        let day = Date().addingTimeInterval(6 * 86_400)
        XCTAssertNil(NavDataUpdate.install(from: try make("now", cycle: "2698", from: -1), as: .apt))
        let next = try make("next", cycle: "2699", from: 5), want = try sha(next)
        try NavDataUpdate.park(next, as: .apt, cycle: "2699", sha256: want)
        XCTAssertEqual(NavDataUpdate.activateStagedIfDue(asOf: Date()), [], "not yet")
        XCTAssertNotNil(NavDataUpdate.stagedFile(.apt))
        XCTAssertEqual(NavDataUpdate.activateStagedIfDue(asOf: day), [.apt])
        XCTAssertEqual(try installed(), want)
    }

    func testThePreloadDoesNotHideACorrectionInDownloads() {
        typealias View = DownloadsView
        for preload in [NavDataLibrary.State.staged(cycle: "2699"), .failed("no"), .downloading(0)] {
            XCTAssertNil(View.navRowState(live: nil, preload: preload, hasUpdate: true), "the button shows")
            XCTAssertEqual(View.navRowState(live: nil, preload: preload, hasUpdate: false), preload)
        }
        XCTAssertEqual(View.navRowState(live: .installed(cycle: "2698"), preload: .staged(cycle: "2699"), hasUpdate: true),
                       .installed(cycle: "2698"))
    }
}
