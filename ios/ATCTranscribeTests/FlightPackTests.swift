import XCTest
import MapKit
@testable import ATCTranscribe

/// Packing for a flight: which charts and plates it needs, getting all of them, and saying honestly how it stands.
/// Each test has its own chart library in its own folder, with the network, connection and free space replaced.
@MainActor
final class FlightPackTests: XCTestCase {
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
    /// The whole row of packs.
    private let across = FlightPlan(route: ["40,-105.5", "40,-91.5"])
    /// Only the first few.
    private let short = FlightPlan(route: ["40,-105.5", "40,-105.2"])
    private func ids(_ s: FlightPackStatus?) -> Set<String> { Set((s?.charts?.toGet ?? []).map(\.id)) }

    // MARK: the area

    func testALongDiagonalLegTakesItsCorridorAndNotItsBox() {
        let a = Coord(lat: 30, lon: -100), b = Coord(lat: 45, lon: -80)
        let area = ChartGeo.corridor([a, b])
        func covered(_ c: Coord) -> Bool { let r = ChartGeo.rect(around: c, radiusNM: 1); return area.contains { $0.intersects(r) } }
        for i in 0...40 {
            let c = Geo.interpolate(a, b, fraction: Double(i) / 40)
            XCTAssertTrue(covered(c), "a gap in the corridor at \(c)")
            let side = Geo.bearing(c, i == 40 ? a : b) + 90
            XCTAssertTrue(covered(Geo.destination(from: c, bearingDeg: side, distanceNm: 48)))
            XCTAssertFalse(covered(Geo.destination(from: c, bearingDeg: side, distanceNm: 90)), "too wide at \(c)")
        }
        XCTAssertFalse(covered(Coord(lat: 44, lon: -99)), "inside the bounding box, nowhere near the route")
    }

    func testAnAlternateAndASinglePlaceGetTheSameRadius() {
        let alone = ChartGeo.corridor([], alone: [Coord(lat: 40, lon: -100)])
        XCTAssertEqual(alone.count, 1)
        let near = ChartGeo.rect(around: Geo.destination(from: Coord(lat: 40, lon: -100), bearingDeg: 0, distanceNm: 48), radiusNM: 1)
        XCTAssertTrue(alone[0].intersects(near))
        XCTAssertTrue(ChartGeo.corridor([]).isEmpty)
    }

    func testARealPlanCoversDepartureDestinationAndAlternate() throws {
        let plan = FlightPlan(departure: "KBOS", destination: "KJFK", alternate: "KPIT", route: ["DCT", "QQQQQ"])
        let area = FlightArea.of(plan)
        for icao in ["KBOS", "KJFK", "KPIT"] {
            let c = try XCTUnwrap(AirportCoordinates.coordinate(icao: icao) ?? NavDatabase.resolve(icao, near: nil))
            let spot = ChartGeo.rect(around: c, radiusNM: 1)
            XCTAssertTrue(area.rects.contains { $0.intersects(spot) }, icao)
        }
        let between = ChartGeo.rect(around: Coord(lat: 40.7, lon: -77), radiusNM: 1)
        XCTAssertTrue(area.rects.contains { $0.intersects(between) }, "a diversion after a missed approach flies there")
        XCTAssertEqual(area.unlocated, ["QQQQQ"], "said, not skipped, and DCT is not a place")
    }

    /// KIAH to KDTO is 215 NM, and the chart on the way reaches neither end.
    func testTheWayToADistantAlternateIsCovered() throws {
        let area = FlightArea.of(FlightPlan(departure: "KMSY", destination: "KIAH", alternate: "KDTO"))
        let a = Coord(lat: 29.98, lon: -95.34), b = Coord(lat: 33.20, lon: -97.20)
        for i in 0...10 {
            let spot = ChartGeo.rect(around: Geo.interpolate(a, b, fraction: Double(i) / 10), radiusNM: 1)
            XCTAssertTrue(area.rects.contains { $0.intersects(spot) }, "\(i)")
        }
    }

    func testASmallAirportInTheRouteIsFoundOrNamed() throws {
        // 06A is K06A in the database, and S50 also looks like an airway.
        for (ident, at) in [("06A", Coord(lat: 32.4605, lon: -85.68)), ("S50", Coord(lat: 47.3277, lon: -122.227))] {
            let spot = ChartGeo.rect(around: at, radiusNM: 1)
            for plan in [FlightPlan(departure: "KATL", destination: "KATL", route: [ident]), FlightPlan(departure: ident)] {
                let area = FlightArea.of(plan)
                XCTAssertTrue(area.rects.contains { $0.intersects(spot) }, ident)
                XCTAssertEqual(area.unlocated, [], ident)
            }
        }
        let lost = FlightArea.of(FlightPlan(departure: "KATL", destination: "KATL", route: ["9Q9Q"]))
        XCTAssertEqual(lost.unlocated, ["9Q9Q"], "said, not skipped")
    }

    func testAirwaysProceduresAndSpeedsAreNotLostPlaces() {
        let route = ["DEEZZ5", "GDM", "V1", "ORW", "Q9999", "N0450F350", "DCT", "BOS4"]
        XCTAssertEqual(FlightArea.of(FlightPlan(departure: "KBOS", destination: "KJFK", route: route)).unlocated, [])
    }

    func testOnlyWhereTheFlightGoesMakesItAnotherFlight() {
        var plan = across
        plan.cruiseAltitudeFt = 9000; plan.assignedSquawk = "4231"; plan.callsign = "N1"
        XCTAssertEqual(FlightArea.key(plan), FlightArea.key(across))
        XCTAssertFalse(FlightArea.goesSomewhere(FlightPlan(callsign: "N1")))
        XCTAssertTrue(FlightArea.goesSomewhere(across))
        plan.alternate = "KDEN"
        XCTAssertNotEqual(FlightArea.key(plan), FlightArea.key(across))
    }

    // MARK: packing

    func testFilingAPlanPacksEveryLayerWithNoLimit() async throws {
        try adopt()
        let p = packer()
        p.planChanged(across)
        await until("packed") { p.status?.isPacked == true && !self.library.bulk.isRunning }
        XCTAssertEqual(Set(host.asked).count, 45, "fifteen charts in each of three layers")
        XCTAssertFalse(host.asked.contains { $0.hasPrefix("FAR") })
        XCTAssertEqual(p.status?.charts?.current.count, 45)
        XCTAssertNil(p.notice)
    }

    func testAnOlderCycleIsNotPackedAndIsReplaced() async throws {
        try save("P0_SEC", old)
        try adopt()
        automatic = false
        let p = packer()
        p.planChanged(short)
        await until("looked") { p.status != nil }
        XCTAssertEqual(p.status?.chartsOlder, 1)
        XCTAssertFalse(try XCTUnwrap(p.status).isPacked)
        XCTAssertTrue(host.asked.isEmpty, "the pilot switched packing by itself off")
        await p.packNow()
        await until("packed") { p.status?.isPacked == true }
        XCTAssertTrue(host.asked.contains("P0_SEC"))
    }

    func testTheNextCycleIsPreloadedForTheFlight() async throws {
        DownloadPolicy.shared.precacheNextCycle = true
        try adopt(next: true)
        let p = packer()
        p.planChanged(short)
        await until("pre-loaded") { if case .ready = self.library.precache { return true }; return false }
        let next = try FileManager.default.contentsOfDirectory(atPath: packs.path).filter { $0.contains(self.day(20).name) }
        XCTAssertEqual(next.count, p.status?.charts?.needed)
        XCTAssertGreaterThan(next.count, 0)
    }

    func testLayersOutsideTheTierAreNamedAndNeitherMissingNorPacked() async throws {
        tier = [.vfrCharts]
        try adopt()
        let p = packer()
        p.planChanged(short)
        await until("packed") { p.status?.isPacked == true }
        XCTAssertEqual(p.status?.notIncluded, [.ifrLow, .ifrHigh])
        XCTAssertTrue(host.asked.allSatisfy { $0.hasSuffix("_SEC") })
        tier = []
        await p.refresh()
        XCTAssertEqual(p.status?.notIncluded.count, 3)
        XCTAssertEqual(p.status?.charts?.needed, 0)
    }

    func testWiFiOnlyWaitsSaysSoAndCanBeOverridden() async throws {
        try adopt()
        host.verdict = .needsWiFi
        let p = packer()
        p.planChanged(short)
        await until("told") { p.notice != nil && p.status?.problem != nil }
        XCTAssertTrue(host.asked.isEmpty)
        XCTAssertEqual(p.status?.link, .needsWiFi)
        XCTAssertTrue(try XCTUnwrap(p.notice).detail.contains("Wi-Fi"))
        XCTAssertEqual(p.status?.bytesToGet, ids(p.status).count * host.body.count)
        let link = await p.packNow(anyLink: true)
        XCTAssertEqual(link, .needsWiFi)
        await until("packed") { p.status?.isPacked == true }
        await until("notice gone") { p.notice == nil }
    }

    func testAReturningConnectionPacks() async throws {
        try adopt()
        host.verdict = .offline
        let p = packer()
        p.planChanged(short)
        await until("told") { p.notice != nil }
        host.verdict = .allowed
        library.connectionReturned()
        await until("packed") { p.status?.isPacked == true && p.notice == nil }
    }

    func testANewFlightAsksAgainAfterACancelAndAForegroundDoesNot() async throws {
        try adopt()
        library.cancelBulkDownload()
        let p = packer()
        await p.appBecameActive(short)                       // the plan from last time
        XCTAssertTrue(host.asked.isEmpty, "the pilot said stop")
        XCTAssertNotNil(p.notice, "but is still told")
        p.planChanged(across)
        await until("packed") { p.status?.isPacked == true }
    }

    func testTheFlightGoesFirstAndIsNotHeldBackByALargerDownloadThatDoesNotFit() async throws {
        try adopt()
        automatic = false
        let p = packer()
        p.planChanged(short)
        await until("looked") { p.status != nil }
        let mine = ids(p.status)
        // Room for the flight, and not for all 48.
        host.free = ChartLibrary.precacheReserveBytes + Int64(host.body.count * (mine.count + 1)) + 1
        library.startBulkDownload(layers: FlightPacker.layers)
        await until("stopped") { !self.library.bulk.isRunning && self.library.bulk != .idle }
        XCTAssertEqual(Set(host.asked), mine)
        guard case .incomplete(_, let why) = library.bulk else { return XCTFail("\(library.bulk)") }
        XCTAssertTrue(try XCTUnwrap(why).contains("Not enough space"))
    }

    func testBuildingFromTheFAAStartsOnlyWithTheButton() async throws {
        try XCTSkipIf(ChartPanel.bundled.isEmpty, "no chart panels in the test host")
        host.verdict = .needsWiFi                            // so that a build asked for is seen, and never runs
        defaults.set(day(-3).name, forKey: "atc.chartsBuiltFromFAA")
        try adopt()
        XCTAssertTrue(library.usingFAA)
        let p = packer()
        p.planChanged(short)
        await until("looked") { p.notice != nil }
        await library.resumeDownloads()
        XCTAssertEqual(library.bulk, .idle)
        await p.packNow()
        await until("asked") { if case .incomplete = self.library.bulk { return true }; return false }
    }

    func testWithPackingByItselfOffNothingIsPromisedUntilThePilotAsks() async throws {
        try adopt()
        automatic = false; host.verdict = .needsWiFi
        let p = packer()
        p.planChanged(short)
        await until("told") { p.notice != nil }
        XCTAssertEqual(p.status?.comesByItself, false)
        XCTAssertFalse(try XCTUnwrap(p.notice).detail.contains("Waiting"), "nothing is waiting")
        await p.packNow()
        await until("queued") { p.status?.comesByItself == true && p.notice?.detail.contains("Waiting") == true }
        library.cancelBulkDownload()
        await until("cancelled") { p.status?.comesByItself == false }
        library.liftStop(); await p.packNow()
        host.verdict = .allowed
        library.connectionReturned()
        await until("packed") { p.status?.isPacked == true }
    }

    func testAPlanJustEditedIsNotShownWithTheOldAnswerAndPackTakesTheNewOne() async throws {
        try adopt()
        let p = packer(settle: 0.6)
        p.planChanged(short)
        await until("packed") { p.status?.isPacked == true }
        automatic = false; host.forget()
        p.planChanged(across)
        XCTAssertNil(p.status, "that was about the other flight")
        await p.refresh()
        XCTAssertNil(p.status)
        await p.packNow()
        await until("packed") { p.status?.isPacked == true && p.status?.key == FlightArea.key(self.across) }
        XCTAssertGreaterThan(host.asked.count, 20)
    }

    func testAFlightWithNothingToPackIsNotCalledPacked() async throws {
        try adopt()
        let p = packer()
        p.planChanged(FlightPlan(departure: "EGLL", destination: "LFPG"))
        await until("looked") { p.status != nil }
        let s = try XCTUnwrap(p.status)
        XCTAssertFalse(s.isReady())
        XCTAssertEqual(FlightPackRows.headline(s), "No charts or plates found for this flight")
        XCTAssertNil(p.notice, "there is nothing to download either")
    }

    func testAPlaceThatCannotBeLocatedIsInTheNotice() async throws {
        try adopt()
        let p = packer()
        p.planChanged(FlightPlan(route: ["40,-105.5", "QQQQQ", "40,-105.2"]))
        await until("packed") { p.status?.isPacked == true && p.notice != nil }
        XCTAssertEqual(p.notice?.headline, "Charts near QQQQQ could not be checked")
        p.dismissNotice()
        await p.refresh()
        XCTAssertNil(p.notice, "dismissed stays dismissed")
    }

    func testANoticeNeverDismissedStaysInTheAir() async throws {
        try adopt()
        host.verdict = .offline
        let p = packer()
        p.planChanged(across)
        await until("told") { p.notice != nil }
        p.dismissNotice()
        p.planChanged(short)                                 // another flight, with fewer charts missing
        await until("told of the new one") { p.notice != nil && p.status?.key == FlightArea.key(self.short) }
        inFlight = true
        await p.refresh()
        XCTAssertNotNil(p.notice)
        p.dismissNotice()
        p.planChanged(FlightPlan(route: ["40,-105.5", "40,-105.3"]))
        await until("looked") { p.status != nil }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(p.notice, "an amended route in the air is not news")
    }

    // MARK: plates

    func testClearingThePlatesIsNoticed() async throws {
        try adopt()
        let file = PlateStore.dir.appendingPathComponent("FLIGHTPACKTEST-2601.pdf")
        try Data("%PDF".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        bag.refreshCacheStats()
        automatic = false
        let gone = Counter()
        let p = packer(plates: { _ in .init(needed: 5, missing: gone.count) })
        p.planChanged(FlightPlan(departure: "KBOS"))
        await until("packed") { p.status?.isReady() == true || p.status?.isPacked == true }
        XCTAssertNil(p.notice)
        for _ in 0..<5 { gone.add() }
        bag.clearCache()
        await until("told") { p.notice?.headline == "This flight is missing 5 plates" }
    }

    func testPlatesSwitchedOffInDataActivityAreSaidToBe() async throws {
        try XCTSkipIf(Procedures.forAirport("KBOS").isEmpty, "no bundled plate index")
        try adopt()
        let shared = NetworkActivity.shared, open = Counter()
        shared.setPaused(.plates, true)
        defer { shared.setPaused(.plates, false) }
        bag = PlateBag(fetch: { _ in                         // parked, as the queue parks a plate that is switched off
            for _ in 0..<1000 where open.count == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
            return nil
        })
        defer { open.add() }
        let p = packer(plates: { _ in .init(needed: 10, missing: 10) })
        p.planChanged(FlightPlan(departure: "KBOS"))
        await until("told") { self.bag.isRunning && p.notice != nil }
        await p.refresh()
        XCTAssertEqual(p.status?.isDownloading, false)
        XCTAssertTrue(try XCTUnwrap(p.notice).detail.contains("switched off in Data activity"), p.notice?.detail ?? "")
        shared.setPaused(.plates, false)
        await until("downloading") { p.status?.isDownloading == true }
    }

    func testPlatesThePilotAskedForAreTriedAgainWithPackingByItselfOff() async throws {
        try XCTSkipIf(Procedures.forAirport("KBOS").isEmpty, "no bundled plate index")
        try adopt()
        automatic = false; host.verdict = .offline
        let tried = Counter()
        bag = PlateBag(fetch: { _ in tried.add(); return nil })
        let p = packer(plates: { _ in .init(needed: 10, missing: 10) })
        p.planChanged(FlightPlan(departure: "KBOS"))
        await until("told") { p.notice != nil }
        XCTAssertEqual(p.status?.comesByItself, false)
        await p.packNow()
        await until("tried") { tried.count > 0 && !self.bag.isRunning }
        let once = tried.count
        host.verdict = .allowed
        library.connectionReturned()
        await until("tried again") { tried.count > once }
    }

    func testPlatesArePackedAndAFailureIsNotTriedForever() async throws {
        try XCTSkipIf(Procedures.forAirport("KBOS").isEmpty, "no bundled plate index")
        try adopt()
        let tried = Counter()
        bag = PlateBag(fetch: { _ in tried.add(); return nil })
        let p = packer(plates: { _ in .init(needed: 10, missing: 10) })
        p.planChanged(FlightPlan(departure: "KBOS"))
        await until("plates tried") { tried.count > 0 && !self.bag.isRunning }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let once = tried.count
        XCTAssertFalse(bag.isRunning, "the end of one job must not start the next")
        XCTAssertTrue(try XCTUnwrap(p.notice).headline.contains("10 plates"))
        await p.packAgain()
        await until("tried again") { tried.count > once }
    }

    // MARK: the notice

    private func status(missing: Int = 0, older: Int = 0, plates: Int = 0, downloading: Bool = false,
                        link: DownloadPolicy.Verdict = .allowed) throws -> FlightPackStatus {
        let made = try (0..<(missing + older)).map { i in
            try JSONDecoder().decode(ChartCatalog.Entry.self, from: Data(entry("N\(i)_SEC", [-100, 40, -99, 41], "sectional", now).utf8))
        }
        let c = ChartCoverage(needed: made, onDisk: (0..<older).map { "N\($0)_SEC-\(old).mbtiles" }, cycle: now)
        var s = FlightPackStatus(charts: c, chartDates: .unknown, plates: .init(needed: 20, missing: plates), plateDates: .unknown)
        s.isDownloading = downloading; s.link = link
        return s
    }
    private func notice(_ s: FlightPackStatus) throws -> FlightPackNotice { try XCTUnwrap(FlightPackNotice.make(s, inFlight: false)) }

    func testTheNoticeSaysWhatIsWrong() throws {
        XCTAssertNil(FlightPackNotice.make(try status(), inFlight: false))
        XCTAssertEqual(try notice(status(missing: 3, plates: 1)).headline, "This flight is missing 3 charts and 1 plate")
        XCTAssertEqual(try notice(status(older: 1)).headline, "1 chart for this flight is out of date")
        XCTAssertEqual(try notice(status(older: 2)).headline, "2 charts for this flight are out of date")
        var s = try status(); s.charts = nil
        XCTAssertEqual(try notice(s).headline, "Charts for this flight could not be checked")
        XCTAssertFalse(s.isReady())
    }

    func testADismissedNoticeReturnsOnlyForNews() throws {
        let three = try notice(status(missing: 3))
        let d = FlightPackNotice.Dismissed(key: "A", missing: 3, toGet: 3, whileDownloading: false)
        XCTAssertFalse(three.shows(after: d, key: "A", inFlight: false))
        XCTAssertFalse(try notice(status(missing: 2)).shows(after: d, key: "A", inFlight: false), "better is not news")
        XCTAssertTrue(try notice(status(missing: 4)).shows(after: d, key: "A", inFlight: false), "worse is")
        XCTAssertTrue(try notice(status(missing: 3, older: 1)).shows(after: d, key: "A", inFlight: true), "in the air too")
        XCTAssertTrue(three.shows(after: d, key: "B", inFlight: false), "another flight")
        XCTAssertFalse(three.shows(after: d, key: "B", inFlight: true), "an amended route in the air")
        var early = d; early.whileDownloading = true
        XCTAssertTrue(three.shows(after: early, key: "A", inFlight: false), "it was downloading, and ended short")
        XCTAssertFalse(try notice(status(missing: 3, downloading: true)).shows(after: early, key: "A", inFlight: false))
    }

    func testInTheAirTheTextDoesNotFollowTheConnection() throws {
        let texts = try [status(missing: 2), status(missing: 2, downloading: true), status(missing: 2, link: .offline),
                         status(missing: 2, link: .needsWiFi)].map { FlightPackNotice.make($0, inFlight: true)?.detail }
        XCTAssertEqual(Set(texts).count, 1)
    }

    func testADismissalOutlivesTheAppAndIsForgottenOncePacked() async throws {
        try adopt()
        host.verdict = .offline
        let p = packer()
        p.planChanged(short)
        await until("told") { p.notice != nil }
        p.dismissNotice()
        await p.packAgain()
        XCTAssertNil(p.notice)
        let again = packer()
        await again.appBecameActive(short)
        XCTAssertNil(again.notice, "relaunched in the air: already dismissed")
        host.verdict = .allowed
        await again.packAgain()
        await until("packed") { again.status?.isPacked == true && again.notice == nil }
        await until("forgotten") { self.defaults.data(forKey: "atc.flightPackNoticeDismissed") == nil }
    }

    func testClearingThePlanClearsEverything() async throws {
        try adopt()
        host.verdict = .offline
        let p = packer()
        p.planChanged(short)
        await until("told") { p.notice != nil }
        p.planChanged(nil)
        await until("cleared") { p.notice == nil && p.status == nil }
    }

    func testPackedButExpiredIsNotReady() throws {
        var s = try status()
        XCTAssertTrue(s.isReady())
        s.chartDates = DataProvenance(source: "", cycle: old, effective: nil, expires: Date().addingTimeInterval(-2 * 86_400), ingestedAt: nil)
        s.charts = ChartCoverage(needed: try XCTUnwrap(status(missing: 1).charts).missing, onDisk: ["N0_SEC-\(old).mbtiles"], cycle: old)
        XCTAssertTrue(s.isPacked)
        XCTAssertFalse(s.isReady())
        XCTAssertEqual(FlightPackRows.headline(s), "Packed, but expired")
    }

    // MARK: the full set

    func testTheWholeSetIsOfferedWithItsSizeUntilItIsAskedFor() async throws {
        host.list = nil
        try adopt()
        let guessed = await FullChartOffer.current(library)
        XCTAssertNil(guessed, "a remembered list says nothing about what the server has")
        await library.resumeDownloads()                      // gets the server's own list
        let offer = await FullChartOffer.current(library)
        XCTAssertEqual(offer?.packs, 48)
        XCTAssertEqual(offer?.bytes, 48 * host.body.count)
        let none = await FullChartOffer.current(library, can: { _ in false })
        XCTAssertNil(none, "nothing to offer without a chart tier")
        library.startBulkDownload(layers: FlightPacker.layers)
        let asked = await FullChartOffer.current(library)
        XCTAssertNil(asked)

        XCTAssertFalse(FullChartOffer.isAnswered(defaults))
        FullChartOffer.setAnswered(defaults)
        XCTAssertTrue(FullChartOffer.isAnswered(defaults))
        XCTAssertFalse(FullChartOffer.isAllowedHere, "never over a test")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    func add() { lock.lock(); n += 1; lock.unlock() }
}
