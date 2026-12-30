import XCTest
import MapLibre
@testable import ATCTranscribe

/// The geometry that replaces the engine's dashes and along-line names, and a guard against their return.
final class GlobeOverlayTests: XCTestCase {

    private typealias C = CLLocationCoordinate2D
    private let line = [C(latitude: 40, longitude: -80), C(latitude: 40.5, longitude: -79), C(latitude: 40.2, longitude: -78)]

    private func length(_ p: [C], level: Int, latitude: Double) -> Double {
        GlobeOverlay.Track(p).length * GlobeOverlay.points(level: level, latitude: latitude)
    }
    /// How far a point is from the line, in web-mercator.
    private func off(_ c: C, _ t: GlobeOverlay.Track) -> Double {
        let p = GlobeOverlay.Track([c]).pts[0]
        return zip(t.pts, t.pts.dropFirst()).map { a, b -> Double in
            let dx = Double(b.x - a.x), dy = Double(b.y - a.y)
            let u = min(max((Double(p.x - a.x) * dx + Double(p.y - a.y) * dy) / (dx * dx + dy * dy), 0), 1)
            return hypot(Double(p.x - a.x) - u * dx, Double(p.y - a.y) - u * dy)
        }.min() ?? .infinity
    }

    // MARK: dashes

    func testDashesLieOnTheLineAndKeepBothEnds() {
        let t = GlobeOverlay.Track(line)
        for set in GlobeOverlay.dashes([line], on: 7, off: 4) {
            XCTAssertEqual(set.pieces.first!.first!.latitude, 40, accuracy: 1e-6)
            XCTAssertEqual(set.pieces.last!.last!.longitude, -78, accuracy: 1e-6)
            for p in set.pieces { for c in p { XCTAssertLessThan(off(c, t), 1e-9) } }
        }
    }

    func testEveryZoomHasExactlyOneSetOfDashes() {
        let sets = GlobeOverlay.dashes([line], on: 7, off: 4)
        for z in 0...22 { XCTAssertEqual(sets.filter { $0.zmin <= z && z < $0.zmax }.count, 1, "zoom \(z)") }
    }

    func testDashesAreTheSizeAskedFor() {
        for set in GlobeOverlay.dashes([line], on: 7, off: 4) where set.pieces.count > 20 && set.zmax < 99 {
            let one = length(set.pieces[5], level: set.zmin, latitude: 40.23)
            let next = length([set.pieces[5].last!, set.pieces[6].first!], level: set.zmin, latitude: 40.23)
            XCTAssertEqual(one, 7, accuracy: 0.6, "level \(set.zmin)"); XCTAssertEqual(next, 4, accuracy: 0.6, "level \(set.zmin)")
        }
    }

    func testACornerInsideADashIsKept() {
        let sets = GlobeOverlay.dashes([line], on: 200, off: 20)
        XCTAssertTrue(sets.contains { $0.pieces.contains { $0.count > 2 } })
    }

    func testALoopClosesWithoutASeam() throws {
        let loop = (0...36).map { C(latitude: 40 + 0.1 * sin(Double($0 % 36) * .pi / 18), longitude: -80 + 0.1 * cos(Double($0 % 36) * .pi / 18)) }
        let set = try XCTUnwrap(GlobeOverlay.dashes([loop], on: 7, off: 4).first { $0.zmin == 11 })
        XCTAssertEqual(length([set.pieces.last!.last!, set.pieces[0][0]], level: 11, latitude: 40), 4, accuracy: 0.4)
    }

    func testALongLineStaysBounded() {
        let ocean = [C(latitude: 21, longitude: -157), C(latitude: 40, longitude: -74)]
        let sets = GlobeOverlay.dashes([ocean], on: 12, off: 9.6)
        XCTAssertLessThan(sets.map(\.pieces.count).max()!, 3_100)
        XCTAssertLessThan(sets.reduce(0) { $0 + $1.pieces.count }, 6_500)
        XCTAssertEqual(sets.last!.zmax, 99)
    }

    func testNothingToDraw() {
        XCTAssertTrue(GlobeOverlay.dashes([], on: 7, off: 4).isEmpty)
        XCTAssertTrue(GlobeOverlay.dashes([[line[0]], [line[0], line[0]]], on: 7, off: 4).isEmpty)
        XCTAssertTrue(GlobeOverlay.dashes([[C(latitude: .nan, longitude: 0), line[0]]], on: 7, off: 4).isEmpty)
    }

    func testGlideGapsLieUnderTheRouteAsItIsDrawn() {
        let route = [C(latitude: 32.29, longitude: -106.92), C(latitude: 32.12, longitude: -110.94)]           // KLRU KTUS
        let t = GlobeOverlay.Track(route)
        let half = Geo.interpolate(Coord(lat: 32.29, lon: -106.92), Coord(lat: 32.12, lon: -110.94), fraction: 0.5)
        let gap = [route[0], C(latitude: half.lat, longitude: half.lon)]
        XCTAssertGreaterThan(off(gap[1], t) * 21_600 * 0.85, 0.5, "half a mile or more off before")
        for c in GlobeOverlay.snapped(gap, to: route) { XCTAssertLessThan(off(c, t), 1e-9) }
        let elsewhere = GlobeOverlay.snapped([C(latitude: 45, longitude: -90)], to: route)
        XCTAssertEqual(elsewhere[0].latitude, 45); XCTAssertEqual(elsewhere[0].longitude, -90)
    }

    func testGlideGapsLieOnTheRouteOnALongLegToo() {
        for (a, b) in [(Coord(lat: 39.86, lon: -104.67), Coord(lat: 40.85, lon: -74.06)),                      // KDEN KTEB, 1,395 NM
                       (Coord(lat: 61.17, lon: -150), Coord(lat: 47.45, lon: -122.3)), (Coord(lat: 40.79, lon: -111.98), Coord(lat: 41.98, lon: -87.9))] {
            let route = [C(latitude: a.lat - 1, longitude: a.lon - 1), C(latitude: a.lat, longitude: a.lon), C(latitude: b.lat, longitude: b.lon)]
            let t = GlobeOverlay.Track(Array(route.dropFirst()))
            let gap = stride(from: 0.05, through: 0.95, by: 0.05).map { f -> C in let c = Geo.interpolate(a, b, fraction: f); return C(latitude: c.lat, longitude: c.lon) }
            XCTAssertGreaterThan(gap.map { off($0, t) }.max()!, 0.002, "further off than the old limit")
            let on = GlobeOverlay.snapped(gap, to: route)
            for c in on { XCTAssertLessThan(off(c, t), 1e-9) }
            XCTAssertEqual(on.map(\.longitude), on.map(\.longitude).sorted(), "the gap runs back on itself")
        }
    }

    // MARK: bands

    func testEveryZoomIsInOneBand() {
        for z in stride(from: 0.0, through: 22, by: 0.05) { XCTAssertEqual(GlobeOverlay.bands.filter { $0.from <= z && z < $0.to }.count, 1, "zoom \(z)") }
        XCTAssertEqual(GlobeOverlay.bands[0].suffix, "", "other layers are put in below the plain name")
        for b in GlobeOverlay.bands.dropFirst() { XCTAssertNotEqual(b.from.rounded(), b.from == 0 ? -1 : b.from, "the app parks on whole zooms") }
    }

    /// The margin reaches everything that belongs on the screen, as far north as the United States goes, and no corner moves by
    /// more than a point. With one source for every zoom, Fairbanks at zoom 8 fails the first by 400 points.
    func testTheMarginReachesTheSideOfTheScreenInAlaska() {
        for z in stride(from: 4.5, to: 12, by: 0.05) { for lat in [39.0, 61.2, 64.8, 71] {
            let band = GlobeOverlay.bands.first { $0.from <= z && z < $0.to }!, size = CGSize(width: 1366, height: 1024)
            let tile = pow(2, z - min(floor(z), Double(band.deepest ?? 18))), center = C(latitude: lat, longitude: -150)
            var c = center                                                    // walk east to the side of the screen
            while GlobePlacementRenderTests.truth(c, center: center, zoom: z, size: size).x < size.width, c.longitude < -60 { c.longitude += 0.01 }
            let flat = (c.longitude - center.longitude) / 360 * 512 * pow(2, z)
            XCTAssertLessThan(flat - 683, Double(GlobeOverlay.tileMargin) * tile, "zoom \(z) latitude \(lat)")
            XCTAssertLessThanOrEqual(tile / 16 / 2, 1, "zoom \(z): a corner is rounded by more than a point")
        } }
    }

    func testABandGetsOnlyTheDashesItCanShow() {
        for b in GlobeOverlay.bands { for z in stride(from: b.from, to: min(b.to, 20), by: 0.25) {
            XCTAssertTrue(b.shows(zmin: Int(z), zmax: Int(z) + 1), "\(b.suffix) \(z)")
        } }
        XCTAssertFalse(GlobeOverlay.bands[0].shows(zmin: 3, zmax: 4)); XCTAssertFalse(GlobeOverlay.bands[1].shows(zmin: 12, zmax: 99))
    }

    // MARK: names

    private let everywhere = BBox(minLat: -90, minLon: -180, maxLat: 90, maxLon: 180)

    func testNamesAreNeverUpsideDown() {
        for d in stride(from: -720.0, through: 720, by: 7.5) {
            let a = GlobeOverlay.upright(d)
            XCTAssertGreaterThan(a, -90); XCTAssertLessThanOrEqual(a, 90)
            XCTAssertEqual((a - d).remainder(dividingBy: 180), 0, accuracy: 1e-9)
        }
        let there = GlobeOverlay.names(along: line, in: everywhere, levels: 9...9)
        let back = GlobeOverlay.names(along: line.reversed(), in: everywhere, levels: 9...9)
        XCTAssertEqual(there.map(\.angle).sorted().first!, back.map(\.angle).sorted().first!, accuracy: 0.01)
    }

    func testNamesLieOnTheLineAlongIt() {
        let east = GlobeOverlay.names(along: [C(latitude: 40, longitude: -80), C(latitude: 40, longitude: -78)], in: everywhere, levels: 9...9)
        XCTAssertFalse(east.isEmpty)
        for n in east { XCTAssertEqual(n.angle, 0, accuracy: 0.001); XCTAssertEqual(n.at.latitude, 40, accuracy: 1e-6) }
        let north = GlobeOverlay.names(along: [C(latitude: 40, longitude: -80), C(latitude: 42, longitude: -80)], in: everywhere, levels: 9...9)
        for n in north { XCTAssertEqual(abs(n.angle), 90, accuracy: 0.001) }
        let down = GlobeOverlay.names(along: [C(latitude: 40, longitude: -80), C(latitude: 39, longitude: -79)], in: everywhere, levels: 9...9)
        for n in down { XCTAssertGreaterThan(n.angle, 0, "down to the right is clockwise") }
    }

    func testNamesStayPutWhenTheMapMovesAndWhenItZoomsIn() {
        let west = BBox(minLat: 39, minLon: -81, maxLat: 41, maxLon: -78.8), east = BBox(minLat: 39, minLon: -79.2, maxLat: 41, maxLon: -77)
        let a = GlobeOverlay.names(along: line, in: west, levels: 9...9), b = GlobeOverlay.names(along: line, in: east, levels: 9...9)
        let both = BBox(minLat: 39, minLon: -79.2, maxLat: 41, maxLon: -78.8)
        XCTAssertEqual(a.filter { both.contains(lat: $0.at.latitude, lon: $0.at.longitude) },
                       b.filter { both.contains(lat: $0.at.latitude, lon: $0.at.longitude) })
        let deeper = GlobeOverlay.names(along: line, in: everywhere, levels: 10...10)
        for n in GlobeOverlay.names(along: line, in: everywhere, levels: 9...9) {
            XCTAssertTrue(deeper.contains { abs($0.at.longitude - n.at.longitude) < 1e-6 }, "a name moved")
        }
    }

    func testNamesAreSpacedAndShortLinesHaveNone() {
        let n = GlobeOverlay.names(along: line, in: everywhere, levels: 10...10)
        for (a, b) in zip(n, n.dropFirst()) { XCTAssertLessThanOrEqual(length([a.at, b.at], level: 10, latitude: 40.23), GlobeOverlay.nameSpacing + 1) }
        XCTAssertGreaterThan(n.count, 3)
        XCTAssertTrue(GlobeOverlay.names(along: [C(latitude: 40, longitude: -80), C(latitude: 40, longitude: -79.99)], in: everywhere, levels: 6...6).isEmpty)
    }

    /// The busiest box the app asks for, off the main thread, each time the map comes to rest.
    func testNamingTheAirwaysIsQuick() {
        let box = BBox(minLat: 37, minLon: -81, maxLat: 44, maxLon: -72)
        _ = Airways.inRegion(box)                                             // loads the database
        let t0 = Date(), without = Airways.inRegion(box).count, t1 = Date()
        let f = MapLibreChartView.Coordinator.airwayFeatures(box, want: true, zoom: 7.2), t2 = Date()
        print(String(format: "GLOBE names %d on %d lines: %.0f ms, of which reading %.0f ms", f.names.count, without,
                     t2.timeIntervalSince(t1) * 1000, t1.timeIntervalSince(t0) * 1000))
        XCTAssertGreaterThan(f.names.count, 50)
        XCTAssertLessThan(f.names.count, MapLibreChartView.Coordinator.maxAirwayNames, "some airways would go without")
        XCTAssertLessThan(t2.timeIntervalSince(t1), 1)
    }

    // MARK: zoom 11 to 12

    func testThePlaceUnderAPointIsTheOneDrawnThere() {
        let mid = CGPoint(x: 512, y: 683)
        for lat in [25.0, 39, 61, -34] { for zoom in [11.05, 11.5, 11.95] {
            let center = C(latitude: lat, longitude: -105), size = CGSize(width: 1024, height: 1366)
            func truth(_ c: C) -> CGPoint { GlobePlacementRenderTests.truth(c, center: center, zoom: zoom, size: size) }
            // The engine's answer is the globe alone, whose size also changes with the zoom.
            func globe(_ c: C) -> CGPoint {
                let f = GlobeOverlay.flat(c, center: center, middle: mid, zoom: zoom), t = 12 - zoom, q = truth(c)
                return CGPoint(x: (q.x - f.x * (1 - t)) / t, y: (q.y - f.y * (1 - t)) / t)
            }
            func drawn(_ c: C) -> CGPoint {
                GlobeOverlay.drawn(globe: globe(c), flat: GlobeOverlay.flat(c, center: center, middle: mid, zoom: zoom), zoom: zoom)
            }
            let p = CGPoint(x: 1000, y: 40)
            let c = GlobeOverlay.place(at: p, start: C(latitude: lat + 0.05, longitude: -104.9), zoom: zoom, project: drawn)
            let back = truth(c)
            XCTAssertEqual(back.x, p.x, accuracy: 0.05, "\(lat) \(zoom)"); XCTAssertEqual(back.y, p.y, accuracy: 0.05, "\(lat) \(zoom)")
        } }
    }

    // MARK: rings

    func testAnOpenRingIsClosedAndAClosedOneIsLeftAlone() {
        let ring = GlobeOverlay.closed(line)
        XCTAssertEqual(ring.count, 4); XCTAssertEqual(ring.first!.latitude, ring.last!.latitude)
        XCTAssertEqual(GlobeOverlay.closed(ring).count, 4)
        XCTAssertEqual(GlobeOverlay.closed(Array(line.prefix(2))).count, 2, "a squall line stays a line")
    }

    // MARK: guard

    func testTheStyleCheckCatchesWhatTheEngineDrawsFlat() {
        let src = GlobeOverlay.source("s")
        let good = MLNLineStyleLayer(identifier: "good", source: src), dash = MLNLineStyleLayer(identifier: "dash", source: src)
        dash.lineDashPattern = NSExpression(forConstantValue: [2, 1.5])
        let edge = MLNFillStyleLayer(identifier: "edge", source: src), fill = GlobeOverlay.fill("fill", source: src)
        let along = MLNSymbolStyleLayer(identifier: "along", source: src); along.symbolPlacement = NSExpression(forConstantValue: "line")
        let lying = MLNSymbolStyleLayer(identifier: "lying", source: src); lying.textRotationAlignment = NSExpression(forConstantValue: "map")
        let upright = MLNSymbolStyleLayer(identifier: "upright", source: src)
        upright.textRotationAlignment = NSExpression(forConstantValue: "map"); upright.textPitchAlignment = NSExpression(forConstantValue: "viewport")
        let circle = MLNCircleStyleLayer(identifier: "circle", source: src)
        let bad = GlobeOverlay.flatDrawn([good, dash, edge, fill, along, lying, upright, circle])
        XCTAssertEqual(bad.map { String($0.prefix { $0 != ":" }) }, ["dash", "edge", "along", "lying", "circle"])
    }

    /// Read from the source, so a new layer is caught even if no test draws it. `GlobePlacementRenderTests` asks the live style too.
    func testNoMapFileUsesAFeatureTheEngineDrawsFlat() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ATCTranscribe")
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { throw XCTSkip("source not on this machine") }
        let banned = ["lineDashPattern =", "linePattern =", "lineGradient =", "fillPattern =", "backgroundPattern =", "symbolPlacement =",
                      "MLNCircleStyleLayer(", "MLNHeatmapStyleLayer(", "MLNHillshadeStyleLayer(", "MLNFillExtrusionStyleLayer(",
                      "MLNShapeSource(", "MLNFillStyleLayer(", "textVariableAnchor ="]
        var seen = 0
        for case let f as URL in files where f.pathExtension == "swift" {
            guard let src = try? String(contentsOf: f, encoding: .utf8), src.contains("import MapLibre"), f.lastPathComponent != "GlobeOverlay.swift" else { continue }
            seen += 1
            for b in banned { XCTAssertFalse(src.contains(b), "\(f.lastPathComponent) uses \(b): see GlobeOverlay") }
        }
        if seen == 0 { throw XCTSkip("source not on this machine") }
    }
}
