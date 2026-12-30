import XCTest
@testable import ATCTranscribe

/// One layer that does not fit must not cost the filed flight its own charts, which do.
@MainActor
final class FlightPackSpaceTests: XCTestCase {
    private var root: URL!, packs: URL!, host: ChartKeepTests.Host!, library: ChartLibrary!, bag: PlateBag!
    private var defaults: UserDefaults!, suite = ""
    private var automatic = true, inFlight = false, tier: Set<Capability> = [.vfrCharts, .ifrLowCharts, .ifrHighCharts]
    private var kept = true

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("flight-\(UUID().uuidString)")
        packs = root.appendingPathComponent("charts")
        let incoming = root.appendingPathComponent("incoming")
        for d in [try XCTUnwrap(packs), incoming] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let made = try ChartKeepTests.pack(at: root.appendingPathComponent("made.mbtiles"))
        let host = ChartKeepTests.Host(body: made, dir: incoming)
        self.host = host
        suite = "flight-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        library = ChartLibrary(folder: packs, defaults: defaults, network: NetworkActivity(), policy: { _ in host.verdict },
                               freeSpace: { _ in host.free }, retryDelay: 0, transport: { try await host.get($0) })
        bag = PlateBag(fetch: { _ in nil })
        kept = DownloadPolicy.shared.precacheNextCycle
    }

    override func tearDown() async throws {
        library.cancelBulkDownload(); library.cancelPrecache(); bag.cancel()
        DownloadPolicy.shared.precacheNextCycle = kept
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: helpers

    private func packer(plates: @escaping @Sendable ([String]) -> FlightPackStatus.Plates = { _ in .init() },
                        settle: Double = 0, quiet: Double = 0) -> FlightPacker {
        FlightPacker(library: library, bag: bag, defaults: defaults, hooks: .init(
            automatic: { [unowned self] in self.automatic }, inFlight: { [unowned self] in self.inFlight },
            can: { [unowned self] in self.tier.contains($0) }, plates: plates, settle: settle, quiet: quiet))
    }

    private func day(_ offset: Int) -> (name: String, iso: String) {
        let iso = DataProvenance.iso(Date().addingTimeInterval(Double(offset) * 86_400)), p = iso.split(separator: "-")
        return ("\(p[1])-\(p[2])-\(p[0])", iso)
    }
    private var now: String { day(-10).name }
    private var old: String { day(-66).name }

    private func entry(_ id: String, _ b: [Double], _ dir: String, _ cycle: String) -> String {
        #"{"id":"\#(id)","bounds":[\#(b[0]),\#(b[1]),\#(b[2]),\#(b[3])],"bytes":\#(host.body.count),"path":"c/\#(cycle)/\#(dir)/\#(id).mbtiles"}"#
    }
    /// Packs one degree wide from 106W to 91W at 40N, fifteen in every layer, and one far away in Florida.
    private func adopt(next: Bool = false) throws {
        func layers(_ c: String) -> String {
            func list(_ kind: String, _ dir: String) -> String {
                let row = (0..<15).map { entry("P\($0)_\(kind)", [-106 + Double($0), 39.5, -105 + Double($0), 40.5], dir, c) }
                return (row + [entry("FAR_\(kind)", [-82, 26, -80, 28], dir, c)]).joined(separator: ",")
            }
            return #""sectional":[\#(list("SEC", "sectional"))],"ifrLow":[\#(list("LOW", "ifr"))],"ifrHigh":[\#(list("HIGH", "ifrhigh"))]"#
        }
        let n = day(20)
        let staged = next ? #","next":{"cycle":"\#(n.name)","effective":"\#(n.iso)",\#(layers(n.name))}"# : ""
        let data = Data((#"{"cycle":"\#(now)",\#(layers(now))"# + staged + "}").utf8)
        host.list = data
        library.adoptServer(try JSONDecoder().decode(ChartCatalog.self, from: data), live: true)
    }
    private func save(_ id: String, _ cycle: String) throws { try host.body.write(to: packs.appendingPathComponent("\(id)-\(cycle).mbtiles")) }
    private func until(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<800 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), "timed out: \(what)")
    }
    /// Only the first few.
    private let short = FlightPlan(route: ["40,-105.5", "40,-105.2"])
    private func ids(_ s: FlightPackStatus?) -> Set<String> { Set((s?.charts?.toGet ?? []).map(\.id)) }


    /// The flight's charts come by themselves; then the pilot asks for a whole layer.
    func testALayerThatDoesNotFitDoesNotStopTheFlightsOwnCharts() async throws {
        try adopt()
        let p = packer()
        host.verdict = .needsWiFi                            // hold everything until both have asked
        p.planChanged(short)
        await until("asked") { if case .incomplete = self.library.bulk { return true }; return false }
        let mine = ids(p.status)
        XCTAssertTrue(mine.contains { $0.hasSuffix("_SEC") }, "precondition: charts of another layer")
        host.verdict = .allowed
        // Room for the flight and a few more, and not for the sixteen of the layer.
        host.free = ChartLibrary.precacheReserveBytes + Int64(host.body.count * (mine.count + 3)) + 1
        library.get(mine, ask: .automatic)
        library.startBulkDownload(layers: [.ifrLow])
        await until("stopped") { !self.host.asked.isEmpty && !self.library.bulk.isRunning }
        XCTAssertEqual(Set(host.asked), mine, "all of the flight, and none of the rest")
        guard case .incomplete(let missing, let why) = library.bulk else { return XCTFail("\(library.bulk)") }
        XCTAssertTrue(missing.allSatisfy { $0.hasSuffix("_LOW") }, "\(missing)")
        XCTAssertTrue(try XCTUnwrap(why).contains("Not enough space"), "and the pilot is told why the layer is not here")

        // With room made, asking again gets it.
        host.free = nil
        library.startBulkDownload(layers: [.ifrLow])
        await until("finished") { if case .finished = self.library.bulk { return true }; return false }
    }
}
