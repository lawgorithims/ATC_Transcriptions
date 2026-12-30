import XCTest
import PDFKit
@testable import ATCTranscribe

/// Audit fixes to the data behind the panels: airspace limits above ground, chart block sizes, the AIM text and
/// its PDF search.
final class AuditMinimaDataTests: XCTestCase {

    // MARK: airspace limits

    func testALimitAboveGroundKeepsItsReference() {
        XCTAssertEqual(FAAAirspace.aboveGround(1_000, "FT", "SFC"), 1_000)
        XCTAssertNil(FAAAirspace.aboveGround(0, "FT", "SFC"), "the surface itself")
        XCTAssertNil(FAAAirspace.aboveGround(8_000, "FT", "MSL"))
        XCTAssertNil(FAAAirspace.aboveGround(180, "FL", "STD"))
        XCTAssertNil(FAAAirspace.aboveGround(.nan, "FT", "SFC"))
        XCTAssertNil(FAAAirspace.aboveGround(-9_998, "FT", "SFC"))
    }

    /// Several shelves share a name, so the one wanted is picked by what it must hold.
    private func bundled(_ name: String, where ok: (Airspace) -> Bool = { _ in true }) throws -> Airspace {
        let everywhere = BBox(minLat: -90, minLon: -180, maxLat: 90, maxLon: 180)
        return try XCTUnwrap(NavDatabase.airspaces(intersecting: everywhere).first { $0.name == name && ok($0) })
    }

    func testTheBundledRestrictedAreaReadsAboveGround() throws {
        let r = try bundled("R-2602")
        XCTAssertEqual(MapObjectView.altText(r.ceilingLimit.ft, agl: r.ceilingLimit.agl), "1,000 ft AGL")
        XCTAssertEqual(AirspaceLabelAnnotation.altText(r.ceilingLimit.ft, agl: r.ceilingLimit.agl), "10 AGL")
        XCTAssertEqual(MapObjectView.altText(r.floorLimit.ft, agl: r.floorLimit.agl), "Surface")
        let fallon = try bundled("FALLON NORTH 4 MOA") { $0.ceilingAGLFt == 2_000 }
        XCTAssertEqual(MapObjectView.altText(fallon.ceilingLimit.ft, agl: fallon.ceilingLimit.agl), "2,000 ft AGL")
        XCTAssertEqual(MapObjectView.altText(fallon.floorLimit.ft, agl: fallon.floorLimit.agl), "200 ft AGL")
        XCTAssertEqual(fallon.floorFt, 0, "anything that computes with the floor still gets the safe value")
    }

    func testACeilingOfZeroIsNotShownAsTheSurface() throws {
        XCTAssertNil(try bundled("R-4006") { $0.ceilingFt == 0 }.ceilingLimit.ft)
    }

    func testSeaLevelLimitsReadAsBefore() {
        let a = Airspace(id: 1, cls: "B", name: "X", floorFt: 1_200, ceilingFt: 18_000,
                         bb: BBox(minLat: 0, minLon: 0, maxLat: 1, maxLon: 1), rings: [])
        XCTAssertEqual(MapObjectView.altText(a.floorLimit.ft, agl: a.floorLimit.agl), "1200 ft")
        XCTAssertEqual(AirspaceLabelAnnotation.altText(a.ceilingLimit.ft, agl: a.ceilingLimit.agl), "FL180")
    }

    // MARK: chart blocks

    /// A little-endian tiled palette TIFF header with the given tile size and palette value, and no image.
    private func tiff(tile: UInt32, palette: UInt32) -> Data {
        func le(_ v: UInt32, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) } }
        let entries: [(UInt32, UInt32, UInt32)] = [      // tag, count, value or offset; every type LONG
            (256, 1, 2_000), (257, 1, 2_000), (258, 1, 8), (259, 1, 5), (262, 1, 3), (277, 1, 1),
            (320, 768, 512), (322, 1, tile), (323, 1, tile), (324, 1, 8), (325, 1, 4)]
        var d: [UInt8] = [0x49, 0x49] + le(42, 2) + le(8, 4) + le(UInt32(entries.count), 2)
        for e in entries { d += le(e.0, 2) + le(4, 2) + le(e.1, 4) + le(e.2, 4) }
        d += [UInt8](repeating: 0, count: 512 - d.count)
        for _ in 0..<768 { d += le(palette, 4) }
        return Data(d)
    }
    private func open(_ d: Data) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.tif")
        try d.write(to: f)
        _ = try FAARaster(tiff: f, scratch: dir.appendingPathComponent("s"), threads: 1, isCancelled: { false })
    }

    func testAnAbsurdTileSizeIsRefusedNotMultiplied() {
        XCTAssertThrowsError(try open(tiff(tile: 0xFFFF_FFFF, palette: 0))) {
            XCTAssertEqual($0 as? FAARaster.Failure, .corrupt)
        }
    }
    func testAPaletteValueOutOfRangeDoesNotTrap() {
        XCTAssertThrowsError(try open(tiff(tile: 2_000, palette: 0xFFFF_FFFF)))   // no projection: refused, not crashed
    }

    // MARK: AIM text

    func testAnAIMDownloadWithNoParagraphsIsRefused() {
        func pages(_ each: Int) -> [AIMTextPage] {
            (0..<53).map { i in
                AIMTextPage(file: "p\(i).html", chapter: nil, title: "T", paragraphs: (0..<each).map {
                    AIMParagraph(id: "\(i)-1-\($0)", title: "T", text: "x", file: "p\(i).html")
                })
            }
        }
        XCTAssertFalse(FARAIMLibrary.isSearchable(pages(0)))
        XCTAssertFalse(FARAIMLibrary.isSearchable([]))
        XCTAssertTrue(FARAIMLibrary.isSearchable(pages(8)), "424 paragraphs, about what the AIM has")
    }

    // MARK: AIM PDF search

    private func pdf(pages: Int) throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        let box = CGRect(x: 0, y: 0, width: 612, height: 792)
        try UIGraphicsPDFRenderer(bounds: box).writePDF(to: u) { c in
            for i in 0..<pages {
                c.beginPage()
                ("Transponder rule \(i)" as NSString).draw(at: CGPoint(x: 72, y: 72),
                                                           withAttributes: [.font: UIFont.systemFont(ofSize: 12)])
            }
        }
        return u
    }

    func testSearchesAtTheSameTimeAllFindTheText() async throws {
        let url = try pdf(pages: 50); defer { try? FileManager.default.removeItem(at: url) }
        let searcher = AIMSearcher()
        let counts = await withTaskGroup(of: Int.self) { g in
            for _ in 0..<8 { g.addTask { await searcher.search("transponder", url: url)?.count ?? -1 } }
            return await g.reduce(into: [Int]()) { $0.append($1) }
        }
        XCTAssertEqual(counts, [Int](repeating: 50, count: 8))
    }

    func testAnOvertakenSearchIsSkippedAndAMissingPDFIsNotNoMatch() async throws {
        let url = try pdf(pages: 2); defer { try? FileManager.default.removeItem(at: url) }
        let searcher = AIMSearcher()
        let skipped = await searcher.search("transponder", url: url, isCurrent: { false })
        XCTAssertEqual(skipped?.count, 0)
        let gone = await searcher.search("transponder", url: url.appendingPathExtension("gone"))
        XCTAssertNil(gone)
    }

    @MainActor func testOnlyTheNewestQueryIsShown() async throws {
        let url = try pdf(pages: 5); defer { try? FileManager.default.removeItem(at: url) }
        let s = AIMSearch()
        async let old: Void = s.run("nothing here", url: url)
        async let new: Void = s.run("transponder", url: url)
        _ = await (old, new)
        XCTAssertFalse(s.searching)
        XCTAssertFalse(s.unreadable)
    }
}
