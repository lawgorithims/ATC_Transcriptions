import XCTest
@testable import ATCTranscribe

/// The download queue and the plate downloads: nothing the pilot asked for may be held up by something that is
/// switched off, or by a long run of plates, and a plate that did not arrive must be counted as missing.
@MainActor
final class AuditChartsQueueTests: XCTestCase {
    private final class Log { var ran: [String] = [] }

    private func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<300 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), "timed out: \(what)")
    }

    // MARK: map-1

    func testARowThatIsSwitchedOffHoldsNobodyElseBack() async {
        let q = NetworkActivity(), log = Log()
        q.setPaused(.plates, true)
        let plate = Task { try await q.run("Plate", category: .plates, priority: .urgent) { log.ran.append("plate") } }
        await until("plate parked") { q.jobs.first?.state == .paused }
        let tfr = Task { try await q.run("TFRs", category: .hazards) { log.ran.append("tfr") } }
        let ahead = Task { try await q.run("Ahead of you", category: .charts, priority: .background) { log.ran.append("ahead") } }
        await until("TFRs and background work run") { log.ran.contains("tfr") && log.ran.contains("ahead") }
        XCTAssertFalse(log.ran.contains("plate"), "plates are still off")
        q.setPaused(.plates, false)
        await until("the plate runs once plates are back on") { log.ran.contains("plate") }
        _ = await (plate.result, tfr.result, ahead.result)
    }

    // MARK: map-4

    func testAnEqualAheadHasAClaimOnTheFreeSlot() {
        func may(_ running: Int, ahead: [NetworkActivity.Priority], limit: Int) -> Bool {
            NetworkActivity.mayStart(candidate: .normal, categoryPaused: false,
                                     running: Array(repeating: .normal, count: running), waitingAhead: ahead, limit: limit)
        }
        XCTAssertFalse(may(0, ahead: [.normal], limit: 1))
        XCTAssertTrue(may(0, ahead: [.normal], limit: 3), "with room for both, neither waits")
        XCTAssertFalse(may(2, ahead: [.normal], limit: 3))
        XCTAssertTrue(may(0, ahead: [.background], limit: 1), "less urgent work ahead has no claim")
    }

    func testEqualRequestsAreServedInTheOrderAsked() async {
        let q = NetworkActivity(), log = Log()
        q.setConcurrencyLimit(1)
        var gate: CheckedContinuation<Void, Never>?
        let first = Task { try await q.run("First", category: .plates, priority: .normal) {
            await withCheckedContinuation { gate = $0 }
        } }
        await until("the first one is running") { gate != nil }
        var line: [Task<Void, Error>] = []
        for i in 0..<10 {                                  // plates, with a TFR request sixth in line
            let name = i == 5 ? "TFRs" : "Plate \(i)"
            line.append(Task { try await q.run(name, category: i == 5 ? .hazards : .plates, priority: .normal) {
                try await Task.sleep(nanoseconds: 1_000_000); log.ran.append(name)
            } })
            await until("\(name) in line") { q.jobs.contains { $0.label == name } }
        }
        gate?.resume()
        _ = await first.result
        for t in line { _ = await t.result }
        XCTAssertEqual(log.ran, (0..<10).map { $0 == 5 ? "TFRs" : "Plate \($0)" })
    }

    func testTheBagAsksForPlatesAsRequestedNotAsNeededNow() async throws {
        try XCTSkipIf(Procedures.forAirport("KBOS").isEmpty, "no bundled plate index")
        let net = NetworkActivity.shared
        net.setPaused(.plates, true)                       // parked, so nothing touches the network
        defer { net.setPaused(.plates, false) }
        let pending = Procedures.forAirport("KBOS").filter { !PlateStore.isCached($0) }
        try XCTSkipIf(pending.isEmpty, "every plate is already on this device")
        let bag = PlateBag()
        bag.download(airports: ["KBOS"], label: "KBOS")
        await until("plates queued") { net.jobs.contains { $0.category == .plates && $0.state == .paused } }
        let rows = net.jobs.filter { $0.category == .plates && $0.state == .paused }
        XCTAssertTrue(rows.allSatisfy { $0.priority == .normal }, "urgent plates go ahead of the TFRs")
        bag.cancel()
        await until("rows gone") { !net.jobs.contains { $0.category == .plates && $0.state.isActive } }
    }

    func testRaisingARowSparesItFromAPause() async {
        let q = NetworkActivity(), log = Log()
        let t = Task { try await q.run("Chart pack: X", category: .charts, priority: .background) {
            log.ran.append("start"); try await Task.sleep(nanoseconds: 150_000_000); log.ran.append("end")
        } }
        await until("running") { log.ran == ["start"] }
        q.raise(label: "Chart pack: X", to: .normal)
        q.setPaused(.charts, true)
        _ = await t.result
        XCTAssertEqual(log.ran, ["start", "end"])
    }

    // MARK: map-9

    func testPlatesThatDidNotArriveAreCounted() async throws {
        try XCTSkipIf(Procedures.forAirport("KBOS").isEmpty, "no bundled plate index")
        let none = PlateBag(fetch: { _ in nil })
        none.download(airports: ["KBOS"], label: "KBOS")
        await until("finished") { !none.job.running }
        try XCTSkipIf(none.job.total == 0, "every plate is already on this device")
        XCTAssertEqual(none.job.done, none.job.total)
        XCTAssertEqual(none.job.failed, none.job.total, "a bar that ran to the end must still say nothing arrived")

        let all = PlateBag(fetch: { _ in URL(fileURLWithPath: "/dev/null") })
        all.download(airports: ["KBOS"], label: "KBOS")
        await until("finished") { !all.job.running }
        XCTAssertEqual(all.job.failed, 0)

        none.retry()
        XCTAssertTrue(none.isRunning, "try again asks for the same airports")
        XCTAssertEqual(none.job.failed, 0, "and starts from a clean count")
        none.cancel()
    }

    // MARK: map-14, data-13

    func testADownloadThatIsNotAPlateLeavesNothingBehind() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tmp = dir.appendingPathComponent("a.tmp"), dst = dir.appendingPathComponent("a.pdf")
        let site = try XCTUnwrap(URL(string: "https://example.com/a.pdf"))
        func answer(_ code: Int) throws -> URLResponse {
            try XCTUnwrap(HTTPURLResponse(url: site, statusCode: code, httpVersion: nil, headerFields: nil))
        }
        for (body, code) in [("<html>sign in</html>", 200), ("%PDF-1.4", 404)] {
            try Data(body.utf8).write(to: tmp)
            XCTAssertNil(PlateStore.keep(tmp, try answer(code), at: dst))
            XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path), "\(code) left its file behind")
            XCTAssertFalse(FileManager.default.fileExists(atPath: dst.path))
        }
        try Data("%PDF-1.4".utf8).write(to: tmp)
        XCTAssertEqual(PlateStore.keep(tmp, try answer(200), at: dst), dst)
        XCTAssertEqual(try Data(contentsOf: dst), Data("%PDF-1.4".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path))
    }

    func testPlatesStayOutOfTheICloudBackup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)   // an older version's folder
        defer { try? FileManager.default.removeItem(at: dir) }
        PlateStore.prepare(dir)
        for d in [dir, PlateStore.dir] {
            let fresh = URL(fileURLWithPath: d.path)
            XCTAssertEqual(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        }
    }
}
