import XCTest
@testable import ATCTranscribe

/// Launched too hot to poll: what was saved is still shown, with its age, and nothing is fetched.
@MainActor
final class HotLaunchHazardTests: XCTestCase {

    private var dir = FileManager.default.temporaryDirectory
    private var saved: [String: Any?] = [:]
    private static let keys = ["atc.autoPackBag", "atc.map.tfrs", "atc.alert.convective", "atc.alert.radarcells"]

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("hot-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for k in Self.keys { saved[k] = UserDefaults.standard.object(forKey: k); UserDefaults.standard.set(false, forKey: k) }
    }

    override func tearDown() {
        AppModel.hazardCacheDirectory = nil
        for (k, v) in saved {
            if let v { UserDefaults.standard.set(v, forKey: k) } else { UserDefaults.standard.removeObject(forKey: k) }
        }
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private struct TFROnce: TFRFetching {
        let tfr: TFR
        func fetchActive() async throws -> TFRFetch { TFRFetch(tfrs: [tfr]) }
    }
    private struct NoTFRs: TFRFetching {
        func fetchActive() async throws -> TFRFetch { XCTFail("a paused feed must not fetch"); throw URLError(.cancelled) }
    }
    private struct StormOnce: ConvectiveFetching {
        let cell: ConvectiveCell
        func fetchActive() async -> ConvectiveFetch { ConvectiveFetch(cells: [.sigmet: [cell], .cwa: [], .warning: []]) }
    }
    private struct NoStorms: ConvectiveFetching {
        func fetchActive() async -> ConvectiveFetch { XCTFail("a paused feed must not fetch"); return ConvectiveFetch() }
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(T, Date)] = []
        func add(_ t: T, _ d: Date) { lock.lock(); items.append((t, d)); lock.unlock() }
        var all: [(T, Date)] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private let ring = [Coord(lat: 39, lon: -77), Coord(lat: 39, lon: -76), Coord(lat: 40, lon: -76)]

    /// Save a set as it was `age` seconds ago, through the services' own writer.
    private func save(age: TimeInterval) async {
        let then = Date().addingTimeInterval(-age)
        let folder = dir
        let tfrs = Box<[TFR]>(), storms = Box<[ConvectiveCell]>()
        let tfr = TFR(id: "6/1", type: .security, title: "t", polygon: ring, floorFt: 0, ceilingFt: 3_000)
        let cell = ConvectiveCell(id: "WST-7C", label: "7C", polygon: ring, topsFtMSL: 40_000, baseFtMSL: nil,
                                  observedAt: then, validUntil: then.addingTimeInterval(7_200), severity: nil,
                                  movingFromDeg: nil, motionKt: nil)
        let a = TFRService(config: .init(cacheDirectory: folder, now: { then }), fetcher: TFROnce(tfr: tfr),
                           onUpdate: { tfrs.add($0, $1) })
        let b = ConvectiveSigmetService(config: .init(cacheDirectory: folder, now: { then }), fetcher: StormOnce(cell: cell),
                                        onUpdate: { storms.add($0, $1) })
        await a.sync(enabled: true); await b.sync(enabled: true)
        await waitUntil("both saved sets") {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("tfr_snapshot.json").path)
                && FileManager.default.fileExists(atPath: folder.appendingPathComponent("convective_snapshot.json").path)
        }
        await a.sync(enabled: false); await b.sync(enabled: false)
    }

    func testTheServicesPublishTheSavedSetWithoutFetching() async throws {
        await save(age: 3_600)
        let tfrs = Box<[TFR]>(), storms = Box<[ConvectiveCell]>()
        let a = TFRService(config: .init(cacheDirectory: dir), fetcher: NoTFRs(), onUpdate: { tfrs.add($0, $1) })
        let b = ConvectiveSigmetService(config: .init(cacheDirectory: dir), fetcher: NoStorms(), onUpdate: { storms.add($0, $1) })
        for _ in 0..<2 {
            await a.showSaved(); await a.sync(enabled: false)
            await b.showSaved(); await b.sync(enabled: false)
        }
        XCTAssertEqual(tfrs.all.map { $0.0.map(\.id) }, [["6/1"]], "once, not at every pause")
        XCTAssertEqual(storms.all.map { $0.0.map(\.id) }, [["WST-7C"]])
        XCTAssertEqual(try XCTUnwrap(tfrs.all.first).1.timeIntervalSinceNow, -3_600, accuracy: 30, "with its real age")
        XCTAssertEqual(try XCTUnwrap(storms.all.first).1.timeIntervalSinceNow, -3_600, accuracy: 30)
    }

    func testAHotLaunchDrawsWhatWasSavedAndSaysHowOldItIs() async throws {
        await save(age: 5_400)
        AppModel.hazardCacheDirectory = dir
        let m = AppModel()
        m.thermalSerious = true
        m.stormSignal = { _ in }
        m.showTFRs = true
        m.convectiveAlertsEnabled = true
        await waitUntil("the saved restrictions and storms") { !m.tfrs.isEmpty && !m.convectiveCells.isEmpty }
        XCTAssertEqual(m.tfrs.map(\.id), ["6/1"])
        XCTAssertEqual(m.convectiveCells.map(\.id), ["WST-7C"])
        XCTAssertEqual(m.tfrFeedNote(), "TFRs from 1 h 30 min ago")
        XCTAssertTrue(m.stormFeedNotes().contains("Storm reports from 1 h 30 min ago"), "\(m.stormFeedNotes())")
    }
}
