import XCTest
import MapLibre
import SwiftUI
@testable import ATCTranscribe

/// Draws the real map on the globe, north up and turned, and measures where each overlay's ink lands.
///
/// The engine draws some layer types at the flat-map place while the chart under them is on the globe. A layer is
/// measured by drawing the map with it and without it: every pixel that changed is its ink. The right place comes
/// from `truth`, written here from the engine's own shader so that it does not depend on the code under test.
///
/// One zoom runs in the normal suite. `TEST_RUNNER_GLOBE_SHOTS=/some/folder` runs them all and saves the pictures.
@MainActor
final class GlobePlacementRenderTests: XCTestCase {

    private static let upright = CGSize(width: 1024, height: 1366)       // iPad 13
    private static var size = upright
    private static var turned = 0.0                                      // the map's direction
    private var center = CLLocationCoordinate2D(latitude: 41.6, longitude: -77.4)
    private var window: UIWindow?
    private var coordinator: MapLibreChartView.Coordinator?

    override func setUp() async throws { QuietQueue.begin() }

    override func tearDown() async throws {
        QuietQueue.end()
        coordinator?.teardown(); coordinator = nil
        window?.isHidden = true; window?.rootViewController = nil; window = nil      // or the map stays, and slows the next test
        Self.size = Self.upright; Self.turned = 0
    }

    // MARK: the right place

    /// Where a place belongs on a level map: with the map's direction at 50, north points 50 degrees left of up.
    private static func truth(_ c: CLLocationCoordinate2D, center: CLLocationCoordinate2D, zoom: Double, size: CGSize) -> CGPoint {
        let p = northUp(c, center: center, zoom: zoom, size: size), a = turned * .pi / 180
        let x = Double(p.x) - Double(size.width) / 2, y = Double(p.y) - Double(size.height) / 2
        return CGPoint(x: Double(size.width) / 2 + x * cos(a) + y * sin(a), y: Double(size.height) / 2 - x * sin(a) + y * cos(a))
    }

    /// The same with north up. `mix(flat, globe)` in clip space, as `projectTilePos` does.
    nonisolated static func northUp(_ c: CLLocationCoordinate2D, center: CLLocationCoordinate2D, zoom: Double, size: CGSize) -> CGPoint {
        let world = 512 * pow(2, zoom), rad = Double.pi / 180, d = 1.5 * Double(size.height)
        func my(_ lat: Double) -> Double { 0.5 - log(tan(.pi / 4 + lat * rad / 2)) / (2 * .pi) }
        let fx = (c.longitude - center.longitude) / 360 * world, fy = (my(c.latitude) - my(center.latitude)) * world
        let p = c.latitude * rad, p0 = center.latitude * rad, dl = (c.longitude - center.longitude) * rad
        let t = min(max(12 - zoom, 0), 1), r = world / (2 * .pi) * pow(cos(p0), t) / cos(p0)
        let gx = r * cos(p) * sin(dl), gy = -r * (sin(p) * cos(p0) - cos(p) * sin(p0) * cos(dl))
        let gw = d - r * (sin(p) * sin(p0) + cos(p) * cos(p0) * cos(dl) - 1), w = d * (1 - t) + gw * t
        return CGPoint(x: Double(size.width) / 2 + d * (fx * (1 - t) + gx * t) / w,
                       y: Double(size.height) / 2 + d * (fy * (1 - t) + gy * t) / w)
    }

    /// The place drawn at an offset from the middle of the screen (Newton on `northUp`; near enough to place a test shape).
    private func place(_ dx: Double, _ dy: Double, zoom: Double) -> CLLocationCoordinate2D {
        var c = center
        let world = 512 * pow(2, zoom), a = Self.turned * .pi / 180, x = dx * cos(a) - dy * sin(a), y = dx * sin(a) + dy * cos(a)
        for _ in 0..<30 {
            let p = Self.northUp(c, center: center, zoom: zoom, size: Self.size)
            c.longitude += (Double(Self.size.width) / 2 + x - Double(p.x)) / world * 360
            c.latitude -= (Double(Self.size.height) / 2 + y - Double(p.y)) / world * 360 * cos(c.latitude * .pi / 180)
        }
        return c
    }

    /// Straight on the chart between corners, so sampled there and projected point by point.
    private func screenLine(_ pts: [CLLocationCoordinate2D], zoom: Double) -> [CGPoint] {
        func y(_ lat: Double) -> Double { asinh(tan(lat * .pi / 180)) }
        var out: [CGPoint] = []
        for (a, b) in zip(pts, pts.dropFirst()) {
            let p = Self.truth(a, center: center, zoom: zoom, size: Self.size), q = Self.truth(b, center: center, zoom: zoom, size: Self.size)
            let n = min(max(Int(hypot(p.x - q.x, p.y - q.y)), 50), 40_000)      // about a point apart
            for i in 0...n {
                let t = Double(i) / Double(n)
                let c = CLLocationCoordinate2D(latitude: atan(sinh(y(a.latitude) + (y(b.latitude) - y(a.latitude)) * t)) * 180 / .pi,
                                               longitude: a.longitude + (b.longitude - a.longitude) * t)
                out.append(Self.truth(c, center: center, zoom: zoom, size: Self.size))
            }
        }
        return out
    }

    // MARK: the map

    private func startMap() async throws -> MLNMapView {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let w = UIWindow(windowScene: scene)
        w.frame = CGRect(origin: .zero, size: Self.size)
        w.windowLevel = .alert + 1
        let host = UIViewController(); w.rootViewController = host
        w.isHidden = false; window = w
        let box = UIView(frame: w.bounds); host.view.addSubview(box)
        let c = MapLibreChartView.Coordinator(store: ChartStore(library: ChartLibrary.shared), routeCoords: [])
        c.globeProjection = true
        coordinator = c
        c.mount(in: box, initialCenter: nil, routeFirst: nil)
        for _ in 0..<100 where c.map?.style?.layer(withIdentifier: "ownship-sym") == nil { try await pause(0.1) }
        let map = try XCTUnwrap(c.map)
        XCTAssertNotNil(map.style?.layer(withIdentifier: "ownship-sym"), "the map never got its layers")
        return map
    }

    private func pause(_ s: Double) async throws { try await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    private struct Scene {
        var holds: [ApproachHold] = [], gaps: [[CLLocationCoordinate2D]] = [], route: [CLLocationCoordinate2D] = []
        var tfrs: [TFR] = [], cells: [ConvectiveCell] = [], glide: LZGlidePlan?
    }
    private func coord(_ c: CLLocationCoordinate2D) -> Coord { Coord(lat: c.latitude, lon: c.longitude) }

    /// The same picture at every zoom: shapes well away from the middle, where the two maps differ most.
    private func scene(zoom: Double) -> Scene {
        var s = Scene()
        func at(_ x: Double, _ y: Double) -> CLLocationCoordinate2D { place(x, y, zoom: zoom) }
        let nmPerPt = Geo.nmBetween(coord(at(0, 0)), coord(at(0, -100))) / 100
        s.holds = [ApproachHold(pattern: HoldingPattern(id: "T-10", fix: "HOLDD", coord: coord(at(-330, 280)), inboundCourseMag: 70,
                                                        turn: .right, kind: .missedApproach, legMinutes: 130 * nmPerPt * 60 / 150),
                                entry: nil, arrivingFrom: "here", magneticVariation: 0)]
        s.route = [at(-460, 560), at(-100, 420), at(440, 560)]
        s.gaps = [[at(-280, 490), at(-100, 420), at(170, 490)]]
        let ring = [at(120, -560), at(460, -560), at(460, -260), at(120, -260)].map(coord)
        s.tfrs = [TFR(id: "T", type: .hazards, title: "test", polygon: ring, floorFt: 0, ceilingFt: 8000)]
        let cell = [at(-420, -500), at(-220, -500), at(-220, -320), at(-420, -320)].map(coord)
        s.cells = [ConvectiveCell(id: "R", label: "Radar", polygon: cell, topsFtMSL: 36_500, baseFtMSL: nil, observedAt: Self.now,
                                  validUntil: Self.now.addingTimeInterval(1_800), severity: nil, movingFromDeg: 255,
                                  motionKt: max(180 * nmPerPt * 60 / ConvectiveCellDraw.arrowMinutes, 6))]
        s.cells[0].source = .radar
        let legs = [(at(-60, -540), at(40, -420)), (at(40, -420), at(-60, -300))].map {
            LZGlidePlan.Leg(kind: .base, from: coord($0.0), to: coord($0.1), headingDeg: 0, distanceNm: 1, entryAltFtMSL: 3000,
                            exitAltFtMSL: 2000, glideRatio: 9)
        }
        s.glide = LZGlidePlan(legs: legs, touchdownArea: legs[1].to, finalHeadingDeg: 0, headwindKts: 0, arrivalMarginFt: 100,
                              commit: nil, warnings: [])
        return s
    }
    private static let now = Date(timeIntervalSince1970: 1_798_600_000)

    private func apply(_ s: Scene, to c: MapLibreChartView.Coordinator) {
        c.inGlideGaps = s.gaps; c.inLZGlidePlan = s.glide
        c.inStormCells = s.cells; c.inStormThreatIDs = []; c.inStormAt = Self.now
        c.cacheInputs(layer: .sectional, routeCoords: s.route, breadcrumbCoords: [], radarTemplate: nil, holds: s.holds,
                      ownship: nil, ownshipCourse: nil, ownshipAccuracyM: nil, ownshipIntegrity: .nominal, ownshipOldAge: nil, ownshipSpeedKt: nil,
                      traffic: [], wxTrend: [], tfrs: s.tfrs, showAirspace: true, showNearby: true, showAirways: true,
                      declutter: false, plateOverlay: nil, routeIdents: [], routeLegs: [], focus: nil, restoreCamera: nil,
                      onTap: { _ in }, onAnchors: { _ in }, searchHighlight: nil)
        c.applyLatest()
    }

    // MARK: ink

    private struct Picture { let w: Int, h: Int; let px: [UInt8]; let image: UIImage }

    private func picture() throws -> Picture {
        let view = try XCTUnwrap(window)
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = true
        let img = UIGraphicsImageRenderer(size: Self.size, format: f).image { _ in
            _ = view.drawHierarchy(in: CGRect(origin: .zero, size: Self.size), afterScreenUpdates: true)
        }
        let w = Int(Self.size.width), h = Int(Self.size.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(try XCTUnwrap(img.cgImage), in: CGRect(origin: .zero, size: Self.size))
        return Picture(w: w, h: h, px: px, image: img)
    }

    /// Waits until two pictures in a row are the same, so that charts still loading are not taken for ink.
    private func settle() async throws {
        var last = try picture().px
        for _ in 0..<15 {
            try await pause(1)
            let next = try picture().px
            if zip(last, next).reduce(0, { $0 + (abs(Int($1.0) - Int($1.1)) > 8 ? 1 : 0) }) < 100 { return }
            last = next
        }
        XCTFail("the map never came to rest")
    }

    /// The pixels a layer painted: different while it is hidden, and the same again after. A chart that arrives meanwhile is not.
    private func ink(of plain: [String], map: MLNMapView) async throws -> [CGPoint] {
        let ids = plain.flatMap(GlobeOverlay.names)
        let shown = try picture()
        for id in ids { map.style?.layer(withIdentifier: id)?.isVisible = false }
        try await pause(0.7)
        let hidden = try picture()
        for id in ids { map.style?.layer(withIdentifier: id)?.isVisible = true }
        try await pause(0.7)
        let again = try picture()
        func apart(_ a: Picture, _ b: Picture, _ i: Int) -> Int { (0..<3).reduce(0) { $0 + abs(Int(a.px[i * 4 + $1]) - Int(b.px[i * 4 + $1])) } }
        var out: [CGPoint] = []
        for i in 0..<(shown.w * shown.h) where (4..<shown.w - 4).contains(i % shown.w) && (4..<shown.h - 4).contains(i / shown.w) {
            if apart(shown, hidden, i) > 24, apart(shown, again, i) <= 24 { out.append(CGPoint(x: Double(i % shown.w) + 0.5, y: Double(i / shown.w) + 0.5)) }
        }
        return out
    }

    /// `astray`: how far the ink gets from where it belongs (the 99.5th percentile). `covered`: how much of the line has ink.
    private struct Fit { let ink: Int; let astray: Double; let covered: Double }

    private func fit(_ ink: [CGPoint], to line: [CGPoint]) -> Fit {
        let area = CGRect(origin: .zero, size: Self.size).insetBy(dx: 4, dy: 4)
        let on = line.filter { area.contains($0) }
        guard !ink.isEmpty, !on.isEmpty else { return Fit(ink: ink.count, astray: .infinity, covered: 0) }
        let toLine = distances(from: line), toInk = distances(from: ink)
        let far = ink.map { toLine[index($0)] }.sorted()
        let covered = Double(on.filter { toInk[index($0)] <= 4 }.count) / Double(on.count)
        return Fit(ink: ink.count, astray: Double(far[min(far.count - 1, Int(Double(far.count) * 0.995))]), covered: covered)
    }

    private func index(_ p: CGPoint) -> Int { Int(p.y) * Int(Self.size.width) + Int(p.x) }

    /// Every pixel's distance to the nearest of `points` (two sweeps, right to about 4%).
    private func distances(from points: [CGPoint]) -> [Float] {
        let w = Int(Self.size.width), h = Int(Self.size.height), all = CGRect(origin: .zero, size: Self.size)
        var d = [Float](repeating: 1e6, count: w * h)
        for p in points where all.contains(p) { d[index(p)] = 0 }
        d.withUnsafeMutableBufferPointer { d in
            let s: Float = 1.4142
            var y = 1
            while y < h {
                var x = 1
                while x < w - 1 {
                    let i = y * w + x
                    d[i] = min(d[i], d[i - 1] + 1, d[i - w] + 1, min(d[i - w - 1], d[i - w + 1]) + s)
                    x += 1
                }
                y += 1
            }
            y = h - 2
            while y >= 0 {
                var x = w - 2
                while x > 0 {
                    let i = y * w + x
                    d[i] = min(d[i], d[i + 1] + 1, d[i + w] + 1, min(d[i + w + 1], d[i + w - 1]) + s)
                    x -= 1
                }
                y -= 1
            }
        }
        return d
    }

    // MARK: tests

    func testEveryOverlayIsDrawnWhereItBelongs() async throws {
        let env = ProcessInfo.processInfo.environment, shots = env["GLOBE_SHOTS"]
        let zooms = env["GLOBE_ZOOMS"].map { $0.split(separator: ",").compactMap { Double($0) } }
            ?? (shots == nil ? [8.3] : [4.4, 6, 6.7, 8, 8.5, 10, 10.55, 11.4, 11.5, 12.5])
        let views = zooms.map { ($0, 0.0) } + (shots == nil ? [(8.3, 50), (11.5, 200)] : [(4.4, 50), (6, 200), (8, 50), (8.5, 315), (10, 110), (11.4, 50), (11.5, 200), (12.5, 50)])
        let map = try await startMap(), c = try XCTUnwrap(coordinator)
        XCTAssertEqual(GlobeOverlay.flatDrawn(try XCTUnwrap(map.style).layers), [], "these are drawn at the flat-map place")
        for l in try XCTUnwrap(map.style).layers where l is MLNLineStyleLayer || l is MLNFillStyleLayer {
            let id = (l as? MLNVectorStyleLayer)?.sourceIdentifier ?? ""
            XCTAssertFalse(["airways-labels", "airspace-labels", "nav", "wxtrend", "storm-labels", "tfr-labels", "traffic", "ownship", "route-wpt"].contains(id),
                           "\(l.identifier) would be cut off: its source has no margin")
        }
        for (z, turn) in views {
            Self.turned = turn; c.northLocked = turn == 0
            // Deep in, the middle is a VOR, so that there are airways on the screen.
            center = z > 12 ? .init(latitude: 41.695, longitude: -77.42) : .init(latitude: 41.6, longitude: -77.4)
            let s = scene(zoom: z)
            apply(s, to: c)                                                 // may frame the route: the camera goes after it
            map.setCenter(center, zoomLevel: z, animated: false); map.setDirection(turn, animated: false)
            try await pause(4)
            try await settle()
            XCTAssertEqual(map.zoomLevel, z, accuracy: 0.001); XCTAssertEqual(map.direction, turn, accuracy: 0.001)
            // What the app hangs over the map (rulers, search marker, plate corners, wind) and what a touch means.
            for p in [CGPoint(x: 60, y: 60), CGPoint(x: 960, y: 1300), CGPoint(x: 512, y: 200)] {
                let there = map.convert(p, toCoordinateFrom: map), drawn = Self.truth(there, center: center, zoom: z, size: Self.size)
                let back = map.convert(there, toPointTo: map)
                print(String(format: "GLOBE z%.1f turned %.0f touch at %.0f,%.0f: off %.1f, there and back %.1f", z, turn, p.x, p.y,
                             hypot(drawn.x - p.x, drawn.y - p.y), hypot(back.x - p.x, back.y - p.y)))
                XCTAssertLessThan(hypot(drawn.x - p.x, drawn.y - p.y), 1.5, "a touch at zoom \(z) turned \(turn) means another place")
                XCTAssertLessThan(hypot(back.x - p.x, back.y - p.y), 0.5)
            }
            if let shots { try picture().image.pngData()?.write(to: URL(fileURLWithPath: "\(shots)/z\(z)-\(Int(turn)).png")) }

            func check(_ name: String, _ ids: [String], _ lines: [[CLLocationCoordinate2D]], astray: Double, covered: Double) async throws {
                let line = lines.flatMap { screenLine($0, zoom: z) }
                var f = fit(try await ink(of: ids, map: map), to: line)
                // A busy Mac draws late, and names still loading blink. What is in the wrong place stays there.
                for _ in 0..<6 where f.astray > astray || f.covered < covered {
                    print(String(format: "GLOBE z%.1f turned %.0f %@ again: ink %d astray %.1f covered %.0f%%", z, turn, name, f.ink, f.astray, f.covered * 100))
                    try await pause(2)
                    f = fit(try await ink(of: ids, map: map), to: line)
                }
                print(String(format: "GLOBE z%.1f turned %.0f %@ ink %d astray %.1f covered %.0f%%", z, turn, name, f.ink, f.astray, f.covered * 100))
                XCTAssertLessThanOrEqual(f.astray, astray, "\(name) at zoom \(z) turned \(turn) is drawn away from its place")
                XCTAssertGreaterThanOrEqual(f.covered, covered, "\(name) at zoom \(z) turned \(turn) has parts missing")
            }
            func cl(_ p: [Coord]) -> [CLLocationCoordinate2D] { p.map { .init(latitude: $0.lat, longitude: $0.lon) } }
            let ring = cl(s.tfrs[0].polygon)
            try await check("hold", ["hold-line"], [cl(s.holds[0].pattern.racetrack(magneticVariation: 0))], astray: 4, covered: 0.5)
            try await check("storm arrow", ["storm-arrow-dash", "storm-arrow-line"], [cl(ConvectiveCellDraw.motionArrow(s.cells[0], at: Self.now))],
                            astray: 4, covered: 0.5)
            try await check("glide gap", ["route-glide-gap-line"], s.gaps.map { GlobeOverlay.snapped($0, to: s.route) }, astray: 9, covered: 0.4)
            try await check("armed glide", ["lz-glide-line"], [cl(s.glide!.legs.map(\.from) + [s.glide!.legs[1].to])], astray: 4, covered: 0.5)
            try await check("route", ["route-line"], [s.route], astray: 4, covered: 0.98)
            try await check("TFR outline", ["tfr-outline"], [ring + [ring[0]]], astray: 4, covered: 0.98)
            try await fillCheck("TFR fill", "tfr-fill", ring, zoom: z, map: map)

            let b = map.visibleCoordinateBounds
            let la = (b.ne.latitude - b.sw.latitude) * 0.15, lo = (b.ne.longitude - b.sw.longitude) * 0.15
            let airways = Airways.inRegion(BBox(minLat: b.sw.latitude - la, minLon: b.sw.longitude - lo,
                                                maxLat: b.ne.latitude + la, maxLon: b.ne.longitude + lo)).map { cl($0.points) }
            guard z > 7 else { continue }                                   // this screen is too wide for airways at 6
            XCTAssertFalse(airways.isEmpty, "no airways to check at zoom \(z) turned \(turn)")
            let symbols = map.style?.layers.compactMap { $0 as? MLNSymbolStyleLayer }.filter(\.isVisible) ?? []
            symbols.forEach { $0.isVisible = false }                        // they cover parts of the lines
            try await pause(0.7)
            try await check("airways", ["airways-line"], airways, astray: 4, covered: 0.97)
            symbols.forEach { $0.isVisible = true }
            try await pause(1.5)
            try await check("airway names", ["airways-label"], airways, astray: 14, covered: 0)
        }
    }

    /// Runways are part of an airport's symbol, so the symbol turns with the map.
    func testAirportSymbolsTurnWithTheMap() async throws {
        let map = try await startMap(); _ = coordinator
        for id in ["nav-sym", "route-wpt-sym"] {
            let l = try XCTUnwrap(map.style?.layer(withIdentifier: id) as? MLNSymbolStyleLayer, id)
            XCTAssertEqual("\(try XCTUnwrap(l.iconRotationAlignment.constantValue, id))", "map", id)
        }
    }

    /// The lock can be tapped while two fingers are still turning the map. The map has to go on telling where it is: that is
    /// what loads charts and airspace.
    func testLockingInTheMiddleOfATurnDoesNotStopTheMapFromReporting() async throws {
        let map = try await startMap(), c = try XCTUnwrap(coordinator)
        c.northLocked = false
        apply(Scene(), to: c)
        XCTAssertTrue(map.isRotateEnabled)
        map.setCenter(center, zoomLevel: 8, animated: false); map.setDirection(40, animated: false)
        try await pause(1)
        map.perform(Selector(("notifyGestureDidBegin"))); map.setValue(true, forKey: "rotating")     // what the first move of two fingers does
        c.northLocked = true
        c.applyLatest()
        try await pause(1.5)
        XCTAssertEqual(map.direction, 0, accuracy: 0.5, "locked, but still turned")
        // Something stops the turn back to north part way: it is finished once the map is at rest.
        map.setDirection(25, animated: false)
        try await pause(2)
        XCTAssertEqual(map.direction, 0, accuracy: 0.5, "locked, but left turned")
        var told: SavedMapCamera?
        c.onVisibleRegion = { told = $1 }
        map.setCenter(.init(latitude: 42.4, longitude: -76), zoomLevel: 8, animated: false)
        try await pause(1.5)
        XCTAssertEqual(try XCTUnwrap(told, "the map no longer reports where it is").centerLat, 42.4, accuracy: 0.01)
    }

    /// Tapped right after the lock, a zoom still happens although the screen is being redrawn, and the map still ends north up.
    func testAZoomRightAfterLockingIsNotLost() async throws {
        let map = try await startMap(), c = try XCTUnwrap(coordinator)
        c.northLocked = false
        apply(Scene(), to: c)
        map.setCenter(center, zoomLevel: 8, animated: false); map.setDirection(60, animated: false)
        try await pause(1)
        c.northLocked = true; c.applyLatest()
        try await pause(0.1)
        c.inMapCommand = MapCommandRequest(token: 77, kind: .zoomIn)
        for _ in 0..<12 { c.applyLatest(); try await pause(0.05) }
        try await pause(2)
        XCTAssertGreaterThan(map.zoomLevel, 8.4, "the zoom was cut off")
        XCTAssertEqual(map.direction, 0, accuracy: 0.5, "locked, but left turned")
    }

    /// The map is made again behind every tab. A north arrow left from before would point the wrong way.
    func testANewMapSaysWhichWayIsUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var said: [Double] = []
        let w = UIWindow(windowScene: scene); w.frame = CGRect(origin: .zero, size: Self.size); w.windowLevel = .alert + 1
        w.rootViewController = UIHostingController(rootView: MapLibreChartView(store: ChartStore(library: ChartLibrary.shared), routeCoords: [],
                                                                               onDirection: { said.append($0) }, globeProjection: true))
        w.isHidden = false; window = w
        for _ in 0..<50 where said.isEmpty { try await pause(0.1) }
        XCTAssertEqual(said.first, 0)
        w.rootViewController = nil
        try await pause(0.3)
    }

    /// A map that has been replaced is let go, also while a chart it asked for is still on its way.
    func testAReplacedMapIsLetGo() async throws {
        weak var old: MLNMapView?
        old = try await startMap()
        old?.setCenter(center, zoomLevel: 8, animated: false)
        try await pause(1)                                                        // past the wait before it asks for charts
        coordinator?.teardown(); coordinator = nil
        window?.isHidden = true; window?.rootViewController = nil; window = nil
        for _ in 0..<50 where old != nil { try await pause(0.1) }
        XCTAssertNil(old, "the old map is still in memory")
    }

    /// A tilted map shows far more than its middle says, turned or not.
    func testATiltedMapIsMeasuredByItsCorners() async throws {
        let map = try await startMap()
        map.setCenter(center, zoomLevel: 7, animated: false)
        let camera = map.camera; camera.pitch = 55; camera.heading = 45
        map.setCamera(camera, animated: false)
        let b = map.visibleCoordinateBounds, s = MapLibreChartView.Coordinator.visibleSpan(map)
        XCTAssertGreaterThan(map.camera.pitch, 50)
        XCTAssertEqual(s.lat, b.ne.latitude - b.sw.latitude, accuracy: 0.001)
    }

    /// Turned at the same zoom, the map shows as much as before, so what is drawn and loaded must not change; and the
    /// direction is kept for when the map is made again.
    func testATurnDoesNotCountAsZoomingOut() async throws {
        let map = try await startMap(), c = try XCTUnwrap(coordinator)
        c.northLocked = false
        apply(Scene(), to: c)
        for z in [7.0, 9, 11.5] {
            map.setCenter(center, zoomLevel: z, animated: false); map.setDirection(0, animated: false)
            let up = MapLibreChartView.Coordinator.visibleSpan(map)
            for d in [45.0, 90, 200] {
                map.setDirection(d, animated: false)
                let s = MapLibreChartView.Coordinator.visibleSpan(map)
                XCTAssertEqual(s.lat / up.lat, 1, accuracy: 0.1, "zoom \(z) turned \(d)"); XCTAssertEqual(s.lon / up.lon, 1, accuracy: 0.1, "zoom \(z) turned \(d)")
            }
        }
        var told: SavedMapCamera?
        c.onVisibleRegion = { told = $1 }
        map.setDirection(75, animated: false)
        try await pause(1.5)
        XCTAssertEqual(try XCTUnwrap(told).direction, 75, accuracy: 0.01)
    }

    /// A TFR as big as the screen, in Alaska: every part of it is drawn, and no edge that it does not have. The flat place is
    /// more than twice as far out there. `GLOBE_SHOTS` runs every size and zoom.
    func testNothingIsCutOffInAlaska() async throws {
        let shots = ProcessInfo.processInfo.environment["GLOBE_SHOTS"]
        let fairbanks = CLLocationCoordinate2D(latitude: 64.8, longitude: -147.9), anchorage = CLLocationCoordinate2D(latitude: 61.2, longitude: -149.9)
        let wide = CGSize(width: 1366, height: 1024), eleven = CGSize(width: 1194, height: 834)
        var cases: [(String, CLLocationCoordinate2D, CGSize, Double)] = [("fairbanks", fairbanks, wide, 8), ("anchorage", anchorage, Self.upright, 10)]
        if shots != nil {
            cases += [("anchorage", anchorage, wide, 8), ("anchorage", anchorage, Self.upright, 8), ("fairbanks", fairbanks, Self.upright, 9), ("fairbanks", fairbanks, eleven, 8),
                      ("juneau", .init(latitude: 58.4, longitude: -134.6), wide, 8), ("seattle", .init(latitude: 47.5, longitude: -122.3), wide, 8),
                      ("utqiagvik", .init(latitude: 71.3, longitude: -156.8), wide, 8.65)]
            cases += [5, 6.55, 6.65, 7, 11, 11.45, 11.55].map { ("fairbanks", fairbanks, wide, $0) }
        }
        for (name, mid, size, z) in cases {
            coordinator?.teardown(); window?.isHidden = true; window?.rootViewController = nil
            Self.size = size; center = mid
            let map = try await startMap(), c = try XCTUnwrap(coordinator)
            let x = Double(size.width) / 2 - 12, y = Double(size.height) / 2 - 12
            let ring = [place(-x, -y, zoom: z), place(x, -y, zoom: z), place(x, y, zoom: z), place(-x, y, zoom: z)]
            var s = Scene()
            s.tfrs = [TFR(id: "T", type: .hazards, title: "test", polygon: ring.map(coord), floorFt: 0, ceilingFt: 8000)]
            apply(s, to: c)
            map.setCenter(center, zoomLevel: z, animated: false)
            try await pause(4); try await settle()
            // A busy Mac draws late. What is never drawn still fails below.
            for _ in 0..<10 where try await ink(of: ["tfr-fill"], map: map).isEmpty { try await pause(2) }
            if let shots { try picture().image.pngData()?.write(to: URL(fileURLWithPath: "\(shots)/\(name)-\(Int(size.width))-z\(z).png")) }
            let edge = screenLine(ring + [ring[0]], zoom: z)
            let path = CGMutablePath(); path.addLines(between: edge); path.closeSubpath()
            let got = Set(try await ink(of: ["tfr-fill"], map: map).map { index($0) })
            var want = 0, have = 0
            for y in stride(from: 8, to: Int(size.height) - 8, by: 2) { for x in stride(from: 8, to: Int(size.width) - 8, by: 2)
                where path.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) {
                want += 1; have += got.contains(y * Int(size.width) + x) ? 1 : 0
            } }
            let f = fit(try await ink(of: ["tfr-outline"], map: map), to: edge), filled = Double(have) / Double(max(want, 1))
            print(String(format: "GLOBE %@ %.0fx%.0f z%.2f filled %.1f%% outline covered %.0f%% astray %.1f", name, size.width, size.height, z, filled * 100, f.covered * 100, f.astray))
            XCTAssertGreaterThan(filled, 0.98, "part of a TFR is missing: \(name) zoom \(z)")
            XCTAssertGreaterThan(f.covered, 0.98, "part of its edge is missing: \(name) zoom \(z)")
            XCTAssertLessThan(f.astray, 4, "an edge is drawn that does not exist: \(name) zoom \(z)")
        }
    }

    /// At launch the feeds can be quicker than the map. What comes before its style must not stop the app, nor be lost.
    func testATFRThatComesBeforeTheMapIsReadyIsDrawnLater() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let w = UIWindow(windowScene: scene); w.frame = CGRect(origin: .zero, size: Self.size)
        w.rootViewController = UIViewController(); w.isHidden = false; window = w
        let c = MapLibreChartView.Coordinator(store: ChartStore(library: ChartLibrary.shared), routeCoords: [])
        c.globeProjection = true; coordinator = c
        c.mount(in: try XCTUnwrap(w.rootViewController?.view), initialCenter: nil, routeFirst: nil)
        var s = Scene()
        s.tfrs = [TFR(id: "T", type: .hazards, title: "test", polygon: [Coord(lat: 41, lon: -78), Coord(lat: 41, lon: -77), Coord(lat: 42, lon: -77)], floorFt: 0, ceilingFt: 8000)]
        for _ in 0..<1_000 where c.map?.style?.layer(withIdentifier: "ownship-sym") == nil {
            apply(s, to: c)
            try await pause(0.005)
        }
        let map = try XCTUnwrap(c.map)
        // The bare style has no such source, and is gone too soon to catch here. A debug check on it once stopped the app at launch.
        map.style?.setShapes([MLNPointFeature()], on: "not-there-yet")
        map.setCenter(.init(latitude: 41.4, longitude: -77.4), zoomLevel: 8, animated: false)
        try await pause(3); try await settle()
        let red = try await ink(of: ["tfr-fill"], map: map).count
        XCTAssertGreaterThan(red, 5_000, "the TFR was lost")
    }

    /// Each stretch of zoom has a source of its own. A zoom that crosses from one to the next must not lose the TFR on the way.
    func testATFRDoesNotBlinkWhenAZoomChangesBand() async throws {
        let map = try await startMap(), c = try XCTUnwrap(coordinator)
        center = .init(latitude: 41.6, longitude: -77.4)
        for z in GlobeOverlay.bands.map({ Float($0.from) }) + [7, 8, 9.99] {   // twice would be twice as dark
            let on = GlobeOverlay.names("tfr-fill").compactMap { map.style?.layer(withIdentifier: $0) }.filter { $0.minimumZoomLevel <= z && $0.maximumZoomLevel >= z }
            XCTAssertEqual(on.count, 1, "zoom \(z) is drawn by \(on.map(\.identifier))")
        }
        XCTAssertLessThan(try XCTUnwrap(map.style).layers.count, 230, "near the limit the raster theme asserts")
        // A chart that sharpens after the zoom is not a TFR that went out. The charts come in late, so this is asked each time.
        func charts() -> [MLNStyleLayer] { (map.style?.layers ?? []).filter { $0 is MLNRasterStyleLayer && $0.isVisible } }
        for edge in GlobeOverlay.bands.map(\.from) where edge > 5 { for (from, to) in [(edge - 0.05, edge + 0.05), (edge + 0.05, edge - 0.05)] {
            var s = Scene()
            let ring = [place(-300, -300, zoom: edge), place(300, -300, zoom: edge), place(300, 300, zoom: edge), place(-300, 300, zoom: edge)]
            s.tfrs = [TFR(id: "T\(edge)", type: .hazards, title: "test", polygon: ring.map(coord), floorFt: 0, ceilingFt: 8000)]
            apply(s, to: c)
            var first = try picture(), rest = first, inTheWay = ["not measured"]
            for _ in 0..<5 where !inTheWay.isEmpty {                       // the first zooms bring charts in; then it is done again
                map.setCenter(center, zoomLevel: from, animated: false)
                try await pause(3); try await settle()
                for chart in charts() { chart.isVisible = false }
                try await pause(0.7)
                map.setCenter(center, zoomLevel: to, animated: false)
                try await pause(0.05)
                first = try picture()
                inTheWay = charts().map(\.identifier)
                try await settle()
                rest = try picture()
                inTheWay += charts().map(\.identifier)
            }
            XCTAssertEqual(inTheWay, [], "a chart is in the picture, so the numbers below mean nothing")
            for id in GlobeOverlay.names("tfr-fill") { map.style?.layer(withIdentifier: id)?.isVisible = false }
            try await pause(0.7)
            let bare = try picture()
            for id in GlobeOverlay.names("tfr-fill") { map.style?.layer(withIdentifier: id)?.isVisible = true }
            func apart(_ a: Picture, _ b: Picture) -> Double {              // over a patch well inside the TFR
                var sum = 0, n = 0
                for y in stride(from: 483, to: 883, by: 3) { for x in stride(from: 312, to: 712, by: 3) { for k in 0..<3 {
                    let i = (y * a.w + x) * 4 + k; sum += abs(Int(a.px[i]) - Int(b.px[i])); n += 1
                } } }
                return Double(sum) / Double(n)
            }
            let off = apart(first, rest), fill = apart(rest, bare)
            print(String(format: "GLOBE band %.2f to %.2f: just after %.1f from the settled picture; without its fill %.1f", from, to, off, fill))
            XCTAssertGreaterThan(fill, 10, "the fill is not there at all")
            XCTAssertLessThan(off, fill / 2, "the TFR went out while the zoom crossed \(edge)")
        } }
    }

    /// What the main thread pays each time the storms, airways and TFRs are handed to the map.
    func testHandingOverTheOverlaysIsCheap() async throws {
        let map = try await startMap(), c = try XCTUnwrap(coordinator), style = try XCTUnwrap(map.style)
        map.setCenter(center, zoomLevel: 8, animated: false)
        try await pause(3)
        func ms(_ work: () -> Void) -> Double { let t = CACurrentMediaTime(); work(); return (CACurrentMediaTime() - t) * 1000 }
        c.inStormCells = (0..<12).map { i in                                // as many as the radar gives
            let a = 41.1 + Double(i % 4) * 0.3, o = -77.9 + Double(i / 4) * 0.4
            let p = [(a, o), (a, o + 0.2), (a + 0.2, o + 0.2), (a + 0.2, o)].map { Coord(lat: $0.0, lon: $0.1) }
            var k = ConvectiveCell(id: "C\(i)", label: "Radar", polygon: p, topsFtMSL: 36_500, baseFtMSL: nil, observedAt: Self.now,
                                   validUntil: Self.now.addingTimeInterval(1_800), severity: nil, movingFromDeg: 255, motionKt: 45)
            k.source = .radar
            return k
        }
        var storms: [Double] = []
        for r in 0..<5 { c.inStormAt = Self.now.addingTimeInterval(Double(r) * 48); storms.append(ms { c.updateStormCells(on: map) }); try await pause(0.5) }
        let box = BBox(minLat: 40, minLon: -79.5, maxLat: 43.2, maxLon: -75.3)
        let awy = MapLibreChartView.Coordinator.airwayFeatures(box, want: true, zoom: 8), asp = MapLibreChartView.Coordinator.airspaceFeatures(box, want: true, labels: false).polys
        let lines = (0..<3).map { _ in ms { style.setShapes(awy.lines, on: "airways") } }
        let names = (0..<3).map { _ in ms { (style.source(withIdentifier: "airways-labels") as? MLNShapeSource)?.shape = MLNShapeCollectionFeature(shapes: awy.names) } }
        let areas = (0..<3).map { _ in ms { style.setShapes(asp, on: "airspace") } }
        func list(_ t: [Double]) -> String { t.map { String(format: "%.1f", $0) }.joined(separator: " ") }
        print("GLOBE cost ms: storms \(list(storms)) | \(awy.lines.count) airways \(list(lines)) | \(awy.names.count) names \(list(names)) | \(asp.count) airspaces \(list(areas))")
        XCTAssertLessThan(try XCTUnwrap(storms.min()), 100, "the storms hold up the main thread")
    }

    /// A fill has to reach its whole area and nothing outside it.
    private func fillCheck(_ name: String, _ id: String, _ ring: [CLLocationCoordinate2D], zoom: Double, map: MLNMapView) async throws {
        let path = CGMutablePath(); path.addLines(between: screenLine(ring + [ring[0]], zoom: zoom)); path.closeSubpath()
        let near = path.copy(strokingWithWidth: 5, lineCap: .round, lineJoin: .round, miterLimit: 1)
        let ink = try await ink(of: [id], map: map)
        guard !ink.isEmpty else { return XCTFail("\(name) at zoom \(zoom) is missing") }
        let outside = ink.filter { !path.contains($0) && !near.contains($0) }.count
        let area = ring.map { Self.truth($0, center: center, zoom: zoom, size: Self.size) }
        let full = abs(zip(area, area.dropFirst() + [area[0]]).reduce(0.0) { $0 + Double($1.0.x * $1.1.y - $1.1.x * $1.0.y) }) / 2
        print(String(format: "GLOBE z%.1f %@ filled %.0f%% outside %d px", zoom, name, Double(ink.count - outside) / full * 100, outside))
        XCTAssertLessThan(outside, 60, "\(name) at zoom \(zoom) paints outside its area")
        XCTAssertGreaterThan(Double(ink.count) / full, 0.9, "\(name) at zoom \(zoom) has parts missing")
    }
}
