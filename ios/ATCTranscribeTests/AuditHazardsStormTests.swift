import XCTest
@testable import ATCTranscribe

/// The storm bulletin feeds when one of them fails or overflows, and tornado warnings.
/// Audit hazards-07, -08, -09, -14, -15.
final class AuditHazardsStormTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func cell(_ id: String, _ source: ConvectiveSource, lat: Double = 35, lon: Double = -97,
                      validFor minutes: Double = 60, severity: Int? = nil) -> ConvectiveCell {
        var c = ConvectiveCell(id: id, label: id,
                               polygon: [Coord(lat: lat, lon: lon), Coord(lat: lat, lon: lon + 0.2),
                                         Coord(lat: lat + 0.2, lon: lon + 0.2)],
                               topsFtMSL: nil, baseFtMSL: nil, observedAt: t0,
                               validUntil: t0.addingTimeInterval(minutes * 60), severity: severity,
                               movingFromDeg: nil, motionKt: nil)
        c.source = source
        return c
    }

    private func warning(_ n: Int, lat: Double, lon: Double, event: String = "Severe Thunderstorm Warning",
                         severity: String = "Severe") -> String {
        """
        {"geometry":{"type":"Polygon","coordinates":[[[\(lon),\(lat)],[\(lon + 0.2),\(lat)],
          [\(lon + 0.2),\(lat + 0.2)],[\(lon),\(lat)]]]},
         "properties":{"id":"urn:\(n)","event":"\(event)","onset":"2026-11-03T17:37:00-06:00",
          "ends":"2026-11-03T18:45:00-06:00","severity":"\(severity)","areaDesc":"Rapides, LA"}}
        """
    }
    private func collection(_ rows: [String]) -> Data {
        Data("{\"features\":[\(rows.joined(separator: ","))]}".utf8)
    }

    // MARK: hazards-07

    func testAFailedFeedKeepsItsWarningsUntilTheyLapse() {
        let all = ConvectiveFetch(cells: [.sigmet: [cell("WST-1C", .sigmet)], .cwa: [],
                                          .warning: [cell("SVR-1", .warning, validFor: 40)]])
        let first = ConvectiveSigmetService.merge(all, into: .init(), now: t0)
        XCTAssertEqual(first.completeAt, t0)

        let weak = ConvectiveFetch(cells: [.sigmet: [], .cwa: []], errors: [.warning: "timed out"])
        let t1 = t0.addingTimeInterval(300)
        let second = ConvectiveSigmetService.merge(weak, into: first, now: t1)
        XCTAssertEqual(second.all.map(\.id), ["SVR-1"], "the SIGMET ended; the warning's feed only failed")
        XCTAssertEqual(second.at, t0, "as old as its oldest feed")
        XCTAssertEqual(second.completeAt, t0)

        let late = ConvectiveSigmetService.merge(weak, into: second, now: t0.addingTimeInterval(56 * 60))
        XCTAssertTrue(late.all.isEmpty, "expired by its own terms, past the alert's grace")
    }

    func testASetWithoutSigmetsHasNoAge() {
        let fetch = ConvectiveFetch(cells: [.cwa: [], .warning: [cell("SVR-1", .warning)]])
        let h = ConvectiveSigmetService.merge(fetch, into: .init(), now: t0)
        XCTAssertEqual(h.all.map(\.id), ["SVR-1"], "what was found is still shown")
        XCTAssertNil(h.at)
        XCTAssertNil(h.completeAt)
    }

    private struct Fixed: ConvectiveFetching {
        let fetch: ConvectiveFetch
        func fetchActive() async -> ConvectiveFetch { fetch }
    }
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _states: [ConvectiveStatus] = [], _updates: [(ids: [String], at: Date)] = []
        func add(_ s: ConvectiveStatus) { lock.withLock { _states.append(s) } }
        func add(_ c: [ConvectiveCell], _ at: Date) { lock.withLock { _updates.append((c.map(\.id), at)) } }
        var states: [ConvectiveStatus] { lock.withLock { _states } }
        var updates: [(ids: [String], at: Date)] { lock.withLock { _updates } }
    }
    private func run(_ fetch: ConvectiveFetch, in dir: URL) async -> Log {
        let log = Log(), now = t0
        let cfg = ConvectiveSigmetService.Config(cacheDirectory: dir, now: { now })
        let s = ConvectiveSigmetService(config: cfg, fetcher: Fixed(fetch: fetch),
                                        onUpdate: { log.add($0, $1) }, onStatus: { log.add($0) })
        await s.sync(enabled: true)
        await waitUntil("the first pass") { log.states.count >= 2 }
        await s.sync(enabled: false)
        return log
    }

    func testTheServiceSaysWhichFeedIsMissingAndRemembersEachFeed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let good = await run(ConvectiveFetch(cells: [.sigmet: [], .cwa: [], .warning: [cell("SVR-1", .warning)]]), in: dir)
        XCTAssertEqual(good.states[1], .ok)

        // A relaunch where the warning request fails: the saved warning is still that feed's.
        let part = await run(ConvectiveFetch(cells: [.sigmet: [], .cwa: []], errors: [.warning: "x"]), in: dir)
        XCTAssertEqual(part.states[1], .partial(missing: ["NWS storm warnings"], since: t0))
        XCTAssertEqual(part.updates.last?.ids, ["SVR-1"])

        let none = await run(ConvectiveFetch(errors: [.sigmet: "offline", .cwa: "x", .warning: "x"]), in: dir)
        XCTAssertEqual(none.states[1], .failed(since: t0, reason: "offline"))
        XCTAssertEqual(none.updates.count, 1, "only the saved set; a dead link publishes nothing")
    }

    // MARK: hazards-09

    func testAnUnreadableReplyIsNotFairWeather() {
        for body in ["<html></html>", #"{"status":"error"}"#, #"[{"seriesId":5}]"#, ""] {
            XCTAssertNil(ConvectiveSigmetParser.decode(Data(body.utf8)), body)
        }
        XCTAssertNil(CWAParser.decode(Data(#"{"status":"error"}"#.utf8)))
        XCTAssertNil(SevereWarningParser.decode(Data(#"{"status":503}"#.utf8)))
        XCTAssertEqual(ConvectiveSigmetParser.decode(Data("[]".utf8))?.count, 0)
        XCTAssertEqual(CWAParser.decode(Data("[]".utf8))?.count, 0)
        XCTAssertEqual(SevereWarningParser.decode(Data(#"{"features":[]}"#.utf8))?.count, 0)
    }

    func testTheFetcherReportsAnUnreadableFeedAsFailed() async {
        var f = LiveConvectiveFetcher()
        f.load = { req, _ in
            let url = try XCTUnwrap(req.url)
            let cwa = url.path.hasSuffix("cwa"), alerts = url.host == "api.weather.gov"
            if alerts {
                XCTAssertTrue(url.absoluteString.contains("Tornado%20Warning"))
                XCTAssertTrue(url.absoluteString.contains("Severe%20Thunderstorm%20Warning"))
            }
            let r = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: cwa ? 204 : 200,
                                                  httpVersion: nil, headerFields: nil))
            return (Data((alerts ? #"{"features":[]}"# : cwa ? "" : "<html>").utf8), r)
        }
        let out = await f.fetchActive()
        XCTAssertNil(out.cells[.sigmet])
        XCTAssertNotNil(out.errors[.sigmet])
        XCTAssertEqual(out.cells[.cwa]?.count, 0, "204 is a real none")
        XCTAssertEqual(out.cells[.warning]?.count, 0)
    }

    // MARK: hazards-08

    func testAStormFarDownTheFeedIsKeptWhenItIsTheNearest() {
        let rows = (0..<100).map { i in
            i == 90 ? warning(i, lat: 30, lon: -90)
                    : warning(i, lat: 36 + Double(i / 10), lon: -110 + Double(i % 10) * 2)
        }
        let cells = SevereWarningParser.cells(collection(rows))
        XCTAssertEqual(cells.count, 100)
        let near = ConvectiveFeed.nearest(cells, to: Coord(lat: 30.1, lon: -89.9))
        XCTAssertEqual(near.kept.count, ConvectiveAlert.maxCells)
        XCTAssertEqual(near.cut, 36)
        XCTAssertEqual(near.kept.first?.id, "SVR-urn:90")
    }

    func testWithNoPositionTheMostSevereAreKept() {
        let cells = (0..<70).map { cell("SVR-\($0)", .warning, severity: $0 == 69 ? 6 : 3) }
        let pick = ConvectiveFeed.nearest(cells, to: nil)
        XCTAssertEqual(pick.kept.first?.id, "SVR-69")
        XCTAssertEqual(pick.cut, 6)
        XCTAssertEqual(ConvectiveFeed.nearest(Array(cells.prefix(5)), to: nil).cut, 0)
    }

    // MARK: hazards-14

    func testATornadoWarningIsReadAndNamed() throws {
        let c = try XCTUnwrap(SevereWarningParser.cells(collection([
            warning(1, lat: 31, lon: -92, event: "Tornado Warning", severity: "Severe")])).first)
        XCTAssertEqual(c.label, "Tornado Warning (Rapides, LA)")
        XCTAssertEqual(c.id, "TOR-urn:1")
        XCTAssertEqual(c.severity, 6)
        XCTAssertTrue(SevereWarningParser.cells(collection([
            warning(2, lat: 31, lon: -92, event: "Severe Thunderstorm Watch")])).isEmpty)
    }

    // MARK: corrupt numbers

    func testCorruptAltitudesAndMotionAreUnknown() throws {
        let body = """
        [{"seriesId":"1C","hazard":"CONVECTIVE","validTimeFrom":1800000000,"validTimeTo":1800007200,
          "altitudeHi1":9000000000000000000,"altitudeLow1":-5,"movementDir":210,"movementSpd":9000000000000000000,
          "coords":[{"lat":35,"lon":-97},{"lat":35,"lon":-96},{"lat":36,"lon":-96}]}]
        """
        let c = try XCTUnwrap(ConvectiveSigmetParser.cells(Data(body.utf8)).first)
        XCTAssertNil(c.topsFtMSL, "unknown tops alert at every altitude")
        XCTAssertNil(c.baseFtMSL)
        XCTAssertNil(c.motionKt)
        XCTAssertNil(c.movingFromDeg)
    }
}
