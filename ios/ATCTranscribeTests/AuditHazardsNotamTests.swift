import XCTest
@testable import ATCTranscribe

/// "The FAA reports no NOTAMs" may only follow a readable, complete answer.
/// Audit hazards-13, parse-5, -6, -7, -8.
@MainActor
final class AuditHazardsNotamTests: XCTestCase {

    private func record(_ n: Int, text: String = "RWY 04R/22L CLSD") -> String {
        #"{"properties":{"coreNOTAMData":{"notam":{"number":"01/\#(n)","text":"\#(text)"}}}}"#
    }
    private func body(_ rows: [String], extra: String = "") -> Data {
        Data("{\(extra)\"items\":[\(rows.joined(separator: ","))]}".utf8)
    }

    // MARK: parsing

    func testAnUnreadableReplyThrows() {
        for bad in ["<html></html>", #"{"error":"rate limit"}"#, "[]", #"{"items":[{"x":1},{"x":2}]}"#] {
            XCTAssertThrowsError(try NotamParser.parse(Data(bad.utf8), icao: "KBOS"), bad)
        }
    }

    func testARealEmptyListIsNone() throws {
        XCTAssertEqual(try NotamParser.parse(body([]), icao: "KBOS").notams, [])
        XCTAssertEqual(try NotamParser.parse(Data(#"{"data":[]}"#.utf8), icao: "KBOS").rawCount, 0)
    }

    func testOneBadRecordIsCountedNotFatal() throws {
        let p = try NotamParser.parse(body([record(1), record(2, text: ""), "7"], extra: #""totalPages":3,"#), icao: "KBOS")
        XCTAssertEqual(p.notams.map(\.id), ["01/1"])
        XCTAssertEqual(p.rawCount, 3)
        XCTAssertEqual(p.unreadable, 2)
        XCTAssertEqual(p.totalPages, 3)
    }

    // MARK: paging

    private func page(_ readable: Int, raw: Int, pages: Int? = nil, total: Int? = nil) throws -> NotamParser.Page {
        let one = try XCTUnwrap(NotamParser.parse(body([record(1)]), icao: "KBOS").notams.first)
        return .init(notams: Array(repeating: one, count: readable), rawCount: raw, totalPages: pages, totalCount: total)
    }

    func testAnUnreadableRecordOnAFullPageDoesNotEndTheFetch() async throws {
        let first = try page(999, raw: 1_000), second = try page(5, raw: 5)
        let out = try await LiveNotamFetcher.collect { $0 == 1 ? first : second }
        XCTAssertEqual(out.notams.count, 1_004)
        XCTAssertEqual(out.unreadable, 1)
        XCTAssertFalse(out.truncated)
    }

    func testSmallerPagesThanAskedForAreFollowed() async throws {
        let p = try page(100, raw: 100, pages: 3)
        var asked: [Int] = []
        let out = try await LiveNotamFetcher.collect { asked.append($0); return p }
        XCTAssertEqual(asked, [1, 2, 3])
        XCTAssertEqual(out.notams.count, 300)
        XCTAssertFalse(out.truncated)
    }

    func testThePageCapIsReported() async throws {
        let p = try page(1_000, raw: 1_000)
        let out = try await LiveNotamFetcher.collect { _ in p }
        XCTAssertTrue(out.truncated)
        XCTAssertNotNil(NotamStore.gapText(out))
        XCTAssertNil(NotamStore.gapText(NotamFetch(notams: p.notams)))
    }

    func testAnEmptyPageThatClaimsRecordsIsAFailure() async throws {
        let p = try page(0, raw: 0, total: 12)
        do { _ = try await LiveNotamFetcher.collect { _ in p }; XCTFail("must not read as none") } catch {}
    }

    func testAnUnreadablePageKeepsThePagesThatWereRead() async throws {
        let good = body((0..<20).map { record($0) }, extra: #""totalPages":3,"#)
        let bad = body([#"{"x":1}"#], extra: #""totalPages":3,"#)
        let out = try await LiveNotamFetcher.collect { try NotamParser.parse($0 == 2 ? bad : good, icao: "KBOS") }
        XCTAssertEqual(out.notams.count, 40, "the page after it is read too")
        XCTAssertEqual(out.unreadable, 1)
        XCTAssertEqual(NotamStore.gapText(out), "1 NOTAM could not be read and is not shown.")
    }

    func testNothingReadableOnAnyPageIsStillAFailure() async {
        let bad = body([#"{"x":1}"#], extra: #""totalPages":2,"#)
        do {
            _ = try await LiveNotamFetcher.collect { _ in try NotamParser.parse(bad, icao: "KBOS") }
            XCTFail("must not read as none")
        } catch {}
    }

    func testALaterPageThatDoesNotArriveFailsTheFetch() async throws {
        let first = try page(1_000, raw: 1_000)
        do {
            _ = try await LiveNotamFetcher.collect {
                if $0 == 2 { throw NotamFetchError.transport("timed out") }
                return first
            }
            XCTFail("half a list must not replace an older whole one")
        } catch {}
    }

    // MARK: the store

    private final class Fake: NotamFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var _fail = false
        var fail: Bool { get { lock.withLock { _fail } } set { lock.withLock { _fail = newValue } } }
        func fetch(icao: String) async throws -> NotamFetch {
            if fail { throw NotamFetchError.transport("timed out") }
            let n = Notam(id: "01/1", icao: icao, text: "RWY 04R CLSD", plainText: nil, classification: nil,
                          effectiveStart: nil, effectiveEnd: nil, issued: nil, lat: nil, lon: nil, radiusNm: nil)
            return NotamFetch(notams: [n], truncated: true)
        }
    }

    func testAnEvictedAirportIsNotLeftReadingAsHavingNone() async {
        let store = NotamStore(fetcher: Fake())
        for i in 0..<NotamStore.maxCached + 1 {
            await store.run("K\(i)")
        }
        XCTAssertNil(store.states["K0"], "the oldest goes, with its state")
        XCTAssertEqual(store.notams("K0"), [])
        XCTAssertEqual(store.notams.count, NotamStore.maxCached)
        for i in 1...NotamStore.maxCached { XCTAssertEqual(store.notams("K\(i)").count, 1) }
    }

    func testAFailedRefreshKeepsTheListAndItsAge() async throws {
        let fake = Fake()
        let store = NotamStore(fetcher: fake)
        await store.run("KBOS")
        let at = try XCTUnwrap(store.heldAt("KBOS"))
        XCTAssertNotNil(store.gap("KBOS"))
        fake.fail = true
        await store.run("KBOS")
        let state = try XCTUnwrap(store.states["KBOS"])
        XCTAssertEqual(state, .failed("timed out"))
        XCTAssertEqual(store.notams("KBOS").count, 1)
        XCTAssertEqual(store.heldAt("KBOS"), at)
        XCTAssertTrue(state.showsList(held: 1), "the closure stays on screen")
        XCTAssertFalse(state.showsList(held: 0), "and 'no NOTAMs' never appears under a failure")
    }
}
