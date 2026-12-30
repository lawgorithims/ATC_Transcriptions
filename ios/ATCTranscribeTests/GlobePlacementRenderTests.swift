import XCTest
import MapLibre
@testable import ATCTranscribe

/// Draws the real map on the globe, north up, and measures where each overlay's ink lands.
///
/// The engine draws some layer types at the flat-map place while the chart under them is on the globe. A layer is
/// measured by drawing the map with it and without it: every pixel that changed is its ink. The right place comes
/// from `truth`, written here from the engine's own shader so that it does not depend on the code under test.
///
/// One zoom runs in the normal suite. `TEST_RUNNER_GLOBE_SHOTS=/some/folder` runs them all and saves the pictures.
@MainActor
final class GlobePlacementRenderTests: XCTestCase {

    private static let size = CGSize(width: 1024, height: 1366)          // iPad 13
    private var center = CLLocationCoordinate2D(latitude: 41.6, longitude: -77.4)
    private var window: UIWindow?
    private var coordinator: MapLibreChartView.Coordinator?

    override func tearDown() async throws {
        coordinator?.teardown(); coordinator = nil
        window?.isHidden = true; window = nil
    }

    // MARK: the right place

    /// Where the engine draws a place: north up, level. `mix(flat, globe)` in clip space, as `projectTilePos` does.
    nonisolated static func truth(_ c: CLLocationCoordinate2D, center: CLLocationCoordinate2D, zoom: Double, size: CGSize) -> CGPoint {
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

    /// The place drawn at an offset from the middle of the screen (Newton on `truth`; near enough to place a test shape).
    private func place(_ dx: Double, _ dy: Double, zoom: Double) -> CLLocationCoordinate2D {
        var c = center
        let world = 512 * pow(2, zoom)
        for _ in 0..<30 {
            let p = Self.truth(c, center: center, zoom: zoom, size: Self.size)
            c.longitude += (Double(Self.size.width) / 2 + dx - Double(p.x)) / world * 360
            c.latitude -= (Double(Self.size.height) / 2 + dy - Double(p.y)) / world * 360 * cos(c.latitude * .pi / 180)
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
                      ownship: nil, ownshipCourse: nil, ownshipAccuracyM: nil, ownshipIntegrity: .nominal, ownshipSpeedKt: nil,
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
    private func ink(of ids: [String], map: MLNMapView) async throws -> [CGPoint] {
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
            ?? (shots == nil ? [8.3] : [6, 8, 10, 11.5, 12.5])
        let map = try await startMap(), c = try XCTUnwrap(coordinator)
        XCTAssertEqual(GlobeOverlay.flatDrawn(try XCTUnwrap(map.style).layers), [], "these are drawn at the flat-map place")
        for l in try XCTUnwrap(map.style).layers where l is MLNLineStyleLayer || l is MLNFillStyleLayer {
            let id = (l as? MLNVectorStyleLayer)?.sourceIdentifier ?? ""
            XCTAssertFalse(["airways-labels", "airspace-labels", "nav", "wxtrend", "storm-labels", "tfr-labels", "traffic", "ownship", "route-wpt"].contains(id),
                           "\(l.identifier) would be cut off: its source has no margin")
        }
        for z in zooms {
            // Deep in, the middle is a VOR, so that there are airways on the screen.
            center = z > 12 ? .init(latitude: 41.695, longitude: -77.42) : .init(latitude: 41.6, longitude: -77.4)
            let s = scene(zoom: z)
            apply(s, to: c)                                                 // may frame the route: the camera goes after it
            map.setCenter(center, zoomLevel: z, animated: false)
            try await pause(4)
            try await settle()
            XCTAssertEqual(map.zoomLevel, z, accuracy: 0.001)
            // What the app hangs over the map (rulers, search marker, plate corners, wind) and what a touch means.
            for p in [CGPoint(x: 60, y: 60), CGPoint(x: 960, y: 1300), CGPoint(x: 512, y: 200)] {
                let there = map.drawnCoordinate(at: p, onGlobe: true), drawn = Self.truth(there, center: center, zoom: z, size: Self.size)
                let back = map.drawnPoint(for: there, onGlobe: true), plain = map.convert(there, toPointTo: map)
                print(String(format: "GLOBE z%.1f touch at %.0f,%.0f: off %.1f, there and back %.1f, the engine's own answer off %.1f", z, p.x, p.y,
                             hypot(drawn.x - p.x, drawn.y - p.y), hypot(back.x - p.x, back.y - p.y), hypot(plain.x - drawn.x, plain.y - drawn.y)))
                XCTAssertLessThan(hypot(drawn.x - p.x, drawn.y - p.y), 1.5, "a touch at zoom \(z) means another place")
                XCTAssertLessThan(hypot(back.x - p.x, back.y - p.y), 0.5)
            }
            if let shots { try picture().image.pngData()?.write(to: URL(fileURLWithPath: "\(shots)/z\(z).png")) }

            func check(_ name: String, _ ids: [String], _ lines: [[CLLocationCoordinate2D]], astray: Double, covered: Double) async throws {
                let f = fit(try await ink(of: ids, map: map), to: lines.flatMap { screenLine($0, zoom: z) })
                print(String(format: "GLOBE z%.1f %@ ink %d astray %.1f covered %.0f%%", z, name, f.ink, f.astray, f.covered * 100))
                XCTAssertLessThanOrEqual(f.astray, astray, "\(name) at zoom \(z) is drawn away from its place")
                XCTAssertGreaterThanOrEqual(f.covered, covered, "\(name) at zoom \(z) has parts missing")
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
            XCTAssertFalse(airways.isEmpty, "no airways to check at zoom \(z)")
            let symbols = map.style?.layers.compactMap { $0 as? MLNSymbolStyleLayer }.filter(\.isVisible) ?? []
            symbols.forEach { $0.isVisible = false }                        // they cover parts of the lines
            try await pause(0.7)
            try await check("airways", ["airways-line"], airways, astray: 4, covered: 0.97)
            symbols.forEach { $0.isVisible = true }
            try await pause(1.5)
            try await check("airway names", ["airways-label"], airways, astray: 14, covered: 0)
        }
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
