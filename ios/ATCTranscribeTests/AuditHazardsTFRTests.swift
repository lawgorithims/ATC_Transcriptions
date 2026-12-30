import XCTest
@testable import ATCTranscribe

/// The TFR feed when it goes wrong: a partly failed download, an unreadable list, TFRs with no boundary,
/// limits above ground level and corrupt numbers. Audit hazards-02, -03, -11, -15.
final class AuditHazardsTFRTests: XCTestCase {

    // MARK: fixtures

    private func xml(area: Bool = true, upper: String = "400", code: String = "HEI", uom: String = "FT") -> String {
        let ring = """
        <Avx><codeType>GRC</codeType><geoLat>35.0N</geoLat><geoLong>106.0W</geoLong></Avx>
        <Avx><codeType>GRC</codeType><geoLat>35.0N</geoLat><geoLong>105.9W</geoLong></Avx>
        <Avx><codeType>GRC</codeType><geoLat>35.1N</geoLat><geoLong>105.9W</geoLong></Avx>
        """
        return """
        <TfrNot><TFRAreaGroup>
        <codeDistVerUpper>\(code)</codeDistVerUpper><valDistVerUpper>\(upper)</valDistVerUpper>
        <uomDistVerUpper>\(uom)</uomDistVerUpper>
        <codeDistVerLower>HEI</codeDistVerLower><valDistVerLower>0</valDistVerLower>
        <uomDistVerLower>FT</uomDistVerLower>\(area ? ring : "")</TFRAreaGroup></TfrNot>
        """
    }

    private func tfr(_ id: String, _ title: String = "t") -> TFR {
        TFR(id: id, type: .security, title: title,
            polygon: [Coord(lat: 39, lon: -77), Coord(lat: 39, lon: -76), Coord(lat: 40, lon: -76)],
            floorFt: 0, ceilingFt: 3_000)
    }

    private func stub(_ id: String) -> TFRParser.Stub { .init(id: id, type: "SECURITY", title: "T \(id)") }

    /// Answers the list with `ids` and each detail from `details`; anything absent is a 500.
    private func fetcher(list: String, details: [String: String]) -> LiveTFRFetcher {
        var f = LiveTFRFetcher()
        f.load = { req in
            let url = try XCTUnwrap(req.url)
            func reply(_ body: String?, _ code: Int) throws -> (Data, URLResponse) {
                let r = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
                return (Data((body ?? "").utf8), r)
            }
            if url.path.hasSuffix("exportTfrList") { return try reply(list, 200) }
            let name = url.lastPathComponent
            guard let body = details.first(where: { name == "detail_\($0.key).xml" })?.value else {
                return try reply(nil, 500)
            }
            return try reply(body, 200)
        }
        return f
    }

    // MARK: the list

    func testAnUnreadableListIsNotAnEmptyOne() {
        XCTAssertNil(TFRParser.list(Data("<html>Down for maintenance</html>".utf8)))
        XCTAssertNil(TFRParser.list(Data(#"{"data":[{"notam_id":"6/1"}]}"#.utf8)))
        XCTAssertNil(TFRParser.list(Data(#"[{"id":"6/1"},{"id":"6/2"}]"#.utf8)), "records, but no usable id")
        XCTAssertEqual(TFRParser.list(Data("[]".utf8))?.count, 0)
    }

    func testAnUnreadableOrEmptyListFailsTheFetch() async {
        for body in ["<html></html>", #"{"error":"x"}"#, "[]"] {
            do {
                _ = try await fetcher(list: body, details: [:]).fetchActive()
                XCTFail("\(body) must not read as no TFRs")
            } catch {}
        }
    }

    // MARK: the details

    func testTheFetchReportsWhatFailedAndWhatHasNoBoundary() async throws {
        let list = #"[{"notam_id":"6/1"},{"notam_id":"6/2","description":"McGregor, TX"},{"notam_id":"6/3"},{"notam_id":"6/4"}]"#
        let f = fetcher(list: list, details: ["6_1": xml(), "6_2": xml(area: false),
                                              "6_4": "<html>Down for maintenance</html>"])
        let out = try await f.fetchActive()
        XCTAssertEqual(out.tfrs.map(\.id), ["6/1"])
        XCTAssertEqual(out.unmapped.map(\.id), ["6/2"])
        XCTAssertEqual(out.unmapped.first?.title, "McGregor, TX")
        XCTAssertEqual(out.failedIDs.sorted(), ["6/3", "6/4"], "an error page is a failure, not 'no boundary'")
    }

    func testAFileCutShortIsAFailure() async throws {
        let whole = xml() + "\n" + xml(upper: "3000")
        let record = whole.replacingOccurrences(of: "</TfrNot>\n<TfrNot>", with: "\n")
        XCTAssertEqual(TFRParser.detail(record, stub: stub("6/1"))?.areas.count, 2)
        XCTAssertTrue(TFRParser.isDetail(record))
        for percent in stride(from: 5, to: 100, by: 5) {
            let cut = String(record.prefix(record.count * percent / 100))
            let out = try await fetcher(list: #"[{"notam_id":"6/1"},{"notam_id":"6/2"}]"#,
                                        details: ["6_1": cut, "6_2": xml()]).fetchActive()
            XCTAssertEqual(out.failedIDs, ["6/1"], "cut at \(percent)%")
        }
    }

    // MARK: carrying over

    func testAFailedDetailKeepsTheLastKnownTFRAndItsAge() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000), t1 = t0.addingTimeInterval(1_800)
        let full = TFRFetch(tfrs: [tfr("6/1"), tfr("6/2"), tfr("6/3")], unmapped: [TFRUnmapped(stub("6/9"))])
        let first = TFRService.merge(full, into: .init(), now: t0, limit: 400)
        XCTAssertEqual(first.at, t0)
        XCTAssertEqual(first.completeAt, t0)

        // 6/1 read again, 6/2 and 6/9 failed, 6/3 no longer listed.
        let weak = TFRFetch(tfrs: [tfr("6/1", "new")], failedIDs: ["6/2", "6/9"])
        let second = TFRService.merge(weak, into: first, now: t1, limit: 400)
        XCTAssertEqual(Set(second.tfrs.map(\.id)), ["6/1", "6/2"])
        XCTAssertEqual(second.tfrs.first { $0.id == "6/1" }?.title, "new")
        XCTAssertEqual(second.unmapped.map(\.id), ["6/9"])
        XCTAssertEqual(second.missing, ["6/2", "6/9"])
        XCTAssertEqual(second.at, t0, "the set is as old as the oldest TFR in it")
        XCTAssertEqual(second.completeAt, t0)
    }

    func testAColdStartWithFailuresIsMarkedIncomplete() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let h = TFRService.merge(TFRFetch(tfrs: [tfr("6/1")], failedIDs: ["6/2"]), into: .init(), now: now, limit: 400)
        XCTAssertEqual(h.missing, ["6/2"])
        XCTAssertEqual(h.at, now)
        XCTAssertNil(h.completeAt)
    }

    // MARK: the service

    private final class Script: TFRFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [Result<TFRFetch, Error>]
        init(_ steps: [Result<TFRFetch, Error>]) { self.steps = steps }
        func fetchActive() async throws -> TFRFetch {
            let next = lock.withLock { steps.isEmpty ? nil : steps.removeFirst() }
            guard let next else { throw URLError(.notConnectedToInternet) }
            return try next.get()
        }
    }
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _sets: [[String]] = [], _states: [TFRStatus] = []
        func add(_ t: [TFR]) { lock.withLock { _sets.append(t.map(\.id).sorted()) } }
        func add(_ s: TFRStatus) { lock.withLock { _states.append(s) } }
        var sets: [[String]] { lock.withLock { _sets } }
        var states: [TFRStatus] { lock.withLock { _states } }
    }

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    func testAPartialPassIsRetriedEarlyAndNeverSavedAsComplete() async throws {
        let dir = try tempDir()
        let log = Log()
        let script = Script([.success(TFRFetch(tfrs: [tfr("6/1"), tfr("6/2")])),
                             .success(TFRFetch(tfrs: [tfr("6/1")], failedIDs: ["6/2"]))])
        var cfg = TFRService.Config(refreshInterval: 0.02, backoffBase: 0.02, cacheDirectory: dir)
        let service = TFRService(config: cfg, fetcher: script, onUpdate: { t, _ in log.add(t) },
                                 onStatus: { log.add($0) })
        await service.sync(enabled: true)
        await waitUntil("the failure after the partial pass") {
            log.states.contains { if case .failed = $0.state { return true }; return false }
        }
        await service.sync(enabled: false)
        XCTAssertEqual(log.sets, [["6/1", "6/2"], ["6/1", "6/2"]], "the TFR that failed stays on the map")
        XCTAssertTrue(log.states.contains { if case .partial(["6/2"], _) = $0.state { return true }; return false })

        // A relaunch with no signal: the saved set still holds both, and says how old it is.
        cfg.refreshInterval = 60; cfg.backoffBase = 60
        let relaunch = Log()
        let offline = TFRService(config: cfg, fetcher: Script([]), onUpdate: { t, _ in relaunch.add(t) },
                                 onStatus: { relaunch.add($0) })
        await offline.sync(enabled: true)
        await waitUntil("the offline status") { relaunch.states.count >= 2 }
        await offline.sync(enabled: false)
        XCTAssertEqual(relaunch.sets, [["6/1", "6/2"]])
        guard case .failed(let since, _) = relaunch.states[1].state else { return XCTFail("\(relaunch.states)") }
        XCTAssertNotNil(since)
    }

    // MARK: limits

    func testALimitAboveGroundIsMarked() throws {
        let t = try XCTUnwrap(TFRParser.detail(xml(), stub: stub("6/1")))
        XCTAssertEqual(t.ceilingFt, 400)
        XCTAssertEqual(t.ceilingAGL, true)
        XCTAssertEqual(t.areas.first?.ceilingAGL, true)
        XCTAssertNil(t.floorAGL, "the surface is the surface either way")
        let msl = try XCTUnwrap(TFRParser.detail(xml(upper: "3000", code: "ALT"), stub: stub("6/1")))
        XCTAssertEqual(msl.ceilingAGL, false)
        let back = try JSONDecoder().decode(TFR.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(back, t)
    }

    func testAGLAndMSLAreasHaveNoSingleCeiling() throws {
        let two = xml(upper: "3000", code: "ALT") + xml(upper: "400")
        let t = try XCTUnwrap(TFRParser.detail(two, stub: stub("6/1")))
        XCTAssertEqual(t.areas.map(\.ceilingFt), [3_000, 400])
        XCTAssertNil(t.ceilingFt, "3,000 MSL and 400 AGL cannot be ranked")
        XCTAssertEqual(t.floorFt, 0)
        XCTAssertTrue(t.altitudesVaryByArea)
        // The same number from a different base still varies.
        let same = try XCTUnwrap(TFRParser.detail(xml(code: "ALT") + xml(), stub: stub("6/1")))
        XCTAssertTrue(same.altitudesVaryByArea)
    }

    func testCorruptNumbersAreUnknownNotACrash() throws {
        for bad in ["nan", "inf", "1e30", "1e300"] {
            let t = try XCTUnwrap(TFRParser.detail(xml(upper: bad), stub: stub("6/1")))
            XCTAssertNil(t.ceilingFt, bad)
        }
        XCTAssertNil(try XCTUnwrap(TFRParser.detail(xml(upper: "1e30", uom: "FL"), stub: stub("6/1"))).ceilingFt)
        let arc = xml().replacingOccurrences(of: "</TFRAreaGroup>", with: """
        <Avx><codeType>CWA</codeType><geoLatArc>nanN</geoLatArc><geoLongArc>105.9W</geoLongArc>
        <valRadiusArc>5</valRadiusArc></Avx></TFRAreaGroup>
        """)
        let t = try XCTUnwrap(TFRParser.detail(arc, stub: stub("6/1")))
        XCTAssertTrue(t.polygon.allSatisfy { $0.lat.isFinite && $0.lon.isFinite })
    }

    // MARK: what the pilot reads

    func testStatusNotes() {
        let now = Date(timeIntervalSince1970: 1_800_000_000), then = now.addingTimeInterval(-130 * 60)
        XCTAssertNil(HazardFeedState.ok.note("TFRs", now: now))
        XCTAssertEqual(HazardFeedState.partial(missing: ["6/1", "6/2"], since: then).note("TFRs", now: now),
                       "TFRs incomplete: 6/1, 6/2 not updated. Last complete 2 h 10 min ago.")
        XCTAssertEqual(HazardFeedState.failed(since: then, reason: "x").note("TFRs", now: now),
                       "TFRs not updated for 2 h 10 min")
        XCTAssertEqual(HazardFeedState.failed(since: nil, reason: "x").note("TFRs", now: now),
                       "TFRs unavailable. There may be some not shown.")
        XCTAssertTrue(HazardFeedState.ok.mayReportNone)
        XCTAssertFalse(HazardFeedState.partial(missing: [], since: nil).mayReportNone)
        XCTAssertFalse(HazardFeedState.loading(since: nil).mayReportNone)
    }
}
