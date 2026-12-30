import CoreLocation
import MapLibre
import UIKit

/// Drawing overlays so that they land on the globe.
///
/// The map engine puts solid lines, fills, pictures and symbols placed at a POINT on the globe. Everything else it
/// still draws at the flat-map place, which at zoom 11 and below is 1/cos(latitude) further from the middle of the
/// screen: dashed, patterned and gradient lines, circles, text or icons placed along a line, symbols that lie flat on
/// the map, and the thin edge it adds to a fill. So this app uses none of those: a dashed line is cut into short solid
/// pieces here, and an airway's name is a point with an angle. `flatDrawn` lists offenders for the tests.
///
/// Pieces and names are made once for each whole zoom level and carry the levels they are for, so zooming costs
/// nothing: the engine picks the right set when it builds a tile, as it does for its own dashes.
enum GlobeOverlay {

    // MARK: sources

    /// The engine clips each line and fill to its tile, but at the tile's FLAT place, so without a margin whole bands of a
    /// shape vanish away from the middle of the screen. With one tile of extra shape on every side, what belongs in the band
    /// is there to draw. 512 is a whole tile; at 512 the engine's 16-bit line positions overflow. One tile is not always
    /// enough: see `Banded`.
    static let tileMargin = 508

    static func source(_ id: String, shape: MLNShape? = nil) -> MLNShapeSource {
        MLNShapeSource(identifier: id, shape: shape, options: [.buffer: NSNumber(value: tileMargin)])
    }

    /// For symbols only. The engine clips no symbol, so the margin would just copy each one into its neighbours.
    static func pointSource(_ id: String) -> MLNShapeSource { MLNShapeSource(identifier: id, shape: nil, options: nil) }

    /// A fill with no edge of its own: the engine draws that edge at the flat place. Every fill here has a line layer.
    static func fill(_ id: String, source: MLNSource) -> MLNFillStyleLayer {
        let l = MLNFillStyleLayer(identifier: id, source: source)
        l.fillAntialiased = NSExpression(forConstantValue: false)
        return l
    }

    /// A ring that ends where it starts. An open one is cut along a diagonal wherever a tile edge crosses it.
    static func closed(_ ring: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard let a = ring.first, let b = ring.last, ring.count >= 3 else { return ring }
        return a.latitude == b.latitude && a.longitude == b.longitude ? ring : ring + [a]
    }

    // MARK: zoom bands

    /// A stretch of zoom with a source of its own, whose tiles go no deeper than `deepest`.
    struct Band: Equatable {
        let suffix: String, from: Double, to: Double, deepest: Int?
        /// Could something made for zoom levels `zmin ..< zmax` show here?
        func shows(zmin: Int, zmax: Int) -> Bool { Double(zmin) < to && Double(zmax) > from }
    }

    /// At zoom 11 and below the flat place is up to 1/cos(latitude) further out: 920 points at the side of a 13-inch iPad at
    /// Fairbanks, where one tile just above a whole zoom is 512. So bands of a TFR were missing there, each closed off with a
    /// red edge that does not exist. These sources stop at coarser tiles, which are 1,500 points or more on the screen, and
    /// the margin with them: enough to latitude 71. Coarser still, and lines would be drawn some points off.
    /// The edges keep clear of whole zooms, where the app parks its camera. The first keeps the plain names.
    static let bands = [Band(suffix: "", from: 11.5, to: .infinity, deepest: nil),
                        Band(suffix: "@10", from: 10.6, to: 11.5, deepest: 9), Band(suffix: "@8", from: 8.6, to: 10.6, deepest: 7),
                        Band(suffix: "@6", from: 6.6, to: 8.6, deepest: 5), Band(suffix: "@5", from: 5.1, to: 6.6, deepest: 3),
                        Band(suffix: "@0", from: 0, to: 5.1, deepest: 2)]
    /// A band gets its tiles ready this far outside its edges, so that nothing blinks when a zoom crosses one.
    static let bandLead = 0.4

    static func names(_ id: String) -> [String] { bands.map { id + $0.suffix } }

    /// One line or fill source and its layers, made once for each band. On the flat map there is one, for every zoom.
    /// Reach them with `MLNStyle.lines`, `fills` and `setShapes`, which take the plain name.
    struct Banded {
        let style: MLNStyle
        private let parts: [(band: Band, source: MLNShapeSource)]
        private let split: Bool, from: Double

        init(_ id: String, in style: MLNStyle, onGlobe: Bool, from: Double = 0) {
            self.style = style; self.from = from; split = onGlobe
            parts = GlobeOverlay.bands.filter { onGlobe ? $0.to > from : $0.deepest == nil }.map { b in
                var o: [MLNShapeSourceOption: Any] = [.buffer: NSNumber(value: tileMargin)]
                if let d = b.deepest { o[.maximumZoomLevel] = NSNumber(value: d) }
                return (b, MLNShapeSource(identifier: id + b.suffix, shape: nil, options: o))
            }
            for (b, src) in parts {                                                             // bounded by `bands`
                style.addSource(src)
                guard split else { continue }
                let ready = MLNLineStyleLayer(identifier: src.identifier + "-ready", source: src)   // draws nothing; loads the tiles
                ready.predicate = NSPredicate(format: "nothing == 'here'")   // no shape has it; the engine refuses a plain false
                ready.lineOpacity = NSExpression(forConstantValue: 0)
                limit(ready, b.from - bandLead, b.to + bandLead)
                style.addLayer(ready)
            }
        }

        private func limit(_ l: MLNStyleLayer, _ lo: Double, _ hi: Double) {
            let low = split ? max(lo, from) : from
            if low > 0 { l.minimumZoomLevel = Float(low) }
            if split, hi.isFinite { l.maximumZoomLevel = Float(hi).nextDown }     // the engine counts both ends in
        }
        func line(_ id: String, _ set: (MLNLineStyleLayer) -> Void) {
            for (b, src) in parts {
                let l = MLNLineStyleLayer(identifier: id + b.suffix, source: src)
                set(l); limit(l, b.from, b.to); style.addLayer(l)
            }
        }
        func fill(_ id: String, _ set: (MLNFillStyleLayer) -> Void) {
            for (b, src) in parts {
                let l = GlobeOverlay.fill(id + b.suffix, source: src)
                set(l); limit(l, b.from, b.to); style.addLayer(l)
            }
        }
    }

    // MARK: zoom levels

    static let deepestLevel = 16

    /// Shows a feature only in the zoom levels it was made for.
    static func levelFilter(_ extra: [Any]? = nil) -> NSPredicate {
        var all: [Any] = ["all", ["<=", ["to-number", ["get", "zmin"], 99], ["zoom"]],
                          [">", ["to-number", ["get", "zmax"], 0], ["zoom"]]]
        if let extra { all.append(extra) }
        return NSPredicate(mglJSONObject: all)
    }

    /// Screen points to one unit of web-mercator (the whole world is 1), in the middle of a zoom level.
    static func points(level: Int, latitude: Double) -> Double {
        let zoom = Double(level) + 0.5, t = min(max(12 - zoom, 0), 1)
        let c = max(cos(latitude * .pi / 180), 0.05)
        return 512 * pow(2, zoom) * ((1 - t) + t * pow(c, t))
    }

    // MARK: lines

    /// A line in web-mercator, where the engine draws straight between corners.
    struct Track {
        let pts: [CGPoint]
        let along: [Double]                                   // distance from the start to each corner
        let latitude: Double
        var length: Double { along.last ?? 0 }
        var isLoop: Bool { pts.count > 3 && pts.first == pts.last }

        init(_ line: [CLLocationCoordinate2D]) {
            var p: [CGPoint] = [], d: [Double] = []
            for c in line where c.latitude.isFinite && c.longitude.isFinite {
                let lat = min(max(c.latitude, -85), 85)
                let q = CGPoint(x: c.longitude / 360 + 0.5, y: 0.5 - asinh(tan(lat * .pi / 180)) / (2 * .pi))
                if let last = p.last {
                    let step = Double(hypot(q.x - last.x, q.y - last.y))
                    guard step > 0 else { continue }
                    d.append((d.last ?? 0) + step)
                } else {
                    d.append(0)
                }
                p.append(q)
            }
            pts = p; along = d
            latitude = line.isEmpty ? 0 : line.reduce(0) { $0 + $1.latitude } / Double(line.count)
        }

        private func leg(at s: Double) -> Int {               // the leg that holds distance s
            var lo = 0, hi = along.count - 1
            while hi - lo > 1 { let m = (lo + hi) / 2; if along[m] <= s { lo = m } else { hi = m } }
            return lo
        }
        func point(at s: Double) -> CGPoint {
            guard pts.count >= 2 else { return pts.first ?? .zero }
            let i = leg(at: s), t = min(max((s - along[i]) / (along[i + 1] - along[i]), 0), 1)
            return CGPoint(x: Double(pts[i].x) + Double(pts[i + 1].x - pts[i].x) * t, y: Double(pts[i].y) + Double(pts[i + 1].y - pts[i].y) * t)
        }
        func piece(_ a: Double, _ b: Double) -> [CGPoint] {
            var out = [point(at: a)]
            var i = leg(at: a) + 1
            while i < along.count, along[i] < b { if along[i] > a { out.append(pts[i]) }; i += 1 }
            out.append(point(at: b))
            return out
        }
        static func coordinate(_ p: CGPoint) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: atan(sinh((0.5 - Double(p.y)) * 2 * .pi)) * 180 / .pi, longitude: (Double(p.x) - 0.5) * 360)
        }
    }

    /// The solid pieces for zoom levels `zmin ..< zmax`.
    struct Dashes { let zmin: Int, zmax: Int; let pieces: [[CLLocationCoordinate2D]] }

    /// `lines` cut into dashes `on` points long with `off` between them. A dash is stretched up to 1.5 times by the zoom
    /// inside a level, as the engine's own are. Both ends of a line get a dash, and a loop closes without a seam. Each level
    /// deeper doubles the count; past `maxPieces` the last set made serves every deeper level, with longer dashes.
    static func dashes(_ lines: [[CLLocationCoordinate2D]], on: Double, off: Double, maxPieces: Int = 3_000) -> [Dashes] {
        assert(on > 0 && off > 0, "dashes: a dash and a gap have length")
        let tracks = lines.map(Track.init).filter { $0.length > 0 }
        guard !tracks.isEmpty else { return [] }
        func cut(_ level: Int) -> [[CLLocationCoordinate2D]] {
            tracks.flatMap { t -> [[CLLocationCoordinate2D]] in
                let scale = points(level: level, latitude: t.latitude), period = (on + off) / scale, gap = off / scale
                let n = Int(((t.length + (t.isLoop ? 0 : gap)) / period).rounded())
                guard n >= 2 else { return [t.piece(0, t.length).map(Track.coordinate)] }       // too short to break up
                let fit = t.length / (Double(n) - (t.isLoop ? 0 : off / (on + off))), dash = fit * on / (on + off)
                return (0..<n).map { t.piece(Double($0) * fit, min(Double($0) * fit + dash, t.length)).map(Track.coordinate) }
            }
        }
        var out: [Dashes] = []
        for level in 0...deepestLevel {                                                          // bounded
            let expected = tracks.reduce(0.0) { $0 + $1.length * points(level: level, latitude: $1.latitude) / (on + off) }
            if expected > Double(maxPieces), !out.isEmpty { break }
            let p = cut(level)
            if p.count == tracks.count, let last = out.last, last.pieces.count == p.count {     // still whole: one set will do
                out[out.count - 1] = Dashes(zmin: last.zmin, zmax: level + 1, pieces: last.pieces)
            } else {
                out.append(Dashes(zmin: level, zmax: level + 1, pieces: p))
            }
        }
        if let last = out.popLast() { out.append(Dashes(zmin: last.zmin, zmax: 99, pieces: last.pieces)) }
        assert(out.first?.zmin == 0 && out.last?.zmax == 99, "dashes: a zoom level has none")
        return out
    }

    /// One feature for each zoom level, carrying `attributes`.
    static func dashFeatures(_ lines: [[CLLocationCoordinate2D]], on: Double, off: Double, maxPieces: Int = 3_000,
                             attributes: [String: Any] = [:]) -> [MLNShape & MLNFeature] {
        dashes(lines, on: on, off: off, maxPieces: maxPieces).map { set in
            let parts = set.pieces.map { p -> MLNPolyline in var c = p; return MLNPolyline(coordinates: &c, count: UInt(c.count)) }
            let f = MLNMultiPolylineFeature(polylines: parts)
            f.attributes = attributes.merging(["zmin": set.zmin, "zmax": set.zmax]) { $1 }
            return f
        }
    }

    /// `line` moved onto `route` as it is drawn. The route is drawn straight on the chart between its fixes, and a point part
    /// way along a leg is worked out on the great circle, which bows away from that: nearly a mile on a 200 NM leg, 60 on a
    /// 1,400 NM one. So a point goes to the leg that it makes hardly any longer, and one that fits no leg is left alone.
    static func snapped(_ line: [CLLocationCoordinate2D], to route: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        let fixes = route.filter { $0.latitude.isFinite && $0.longitude.isFinite }
        guard fixes.count >= 2 else { return line }
        func at(_ c: CLLocationCoordinate2D) -> Coord { Coord(lat: c.latitude, lon: c.longitude) }
        let legs = zip(fixes, fixes.dropFirst()).map { (a: $0, b: $1, nm: Geo.nmBetween(at($0), at($1)), track: Track([$0, $1])) }
        return line.map { c in
            guard let p = Track([c]).pts.first else { return c }
            var best = Double.infinity, spot: CGPoint?
            for l in legs where l.track.pts.count == 2 {                                         // bounded by the route's fixes
                let extra = Geo.nmBetween(at(l.a), at(c)) + Geo.nmBetween(at(c), at(l.b)) - l.nm
                guard extra < best, extra <= max(0.1, l.nm * 0.002) else { continue }
                let a = l.track.pts[0], b = l.track.pts[1], dx = Double(b.x - a.x), dy = Double(b.y - a.y)
                let u = min(max((Double(p.x - a.x) * dx + Double(p.y - a.y) * dy) / (dx * dx + dy * dy), 0), 1)
                best = extra; spot = CGPoint(x: Double(a.x) + u * dx, y: Double(a.y) + u * dy)
            }
            return spot.map(Track.coordinate) ?? c
        }
    }

    // MARK: names along a line

    struct Name: Equatable { let zmin: Int, zmax: Int; let at: CLLocationCoordinate2D; let angle: Double
        static func == (a: Name, b: Name) -> Bool {
            a.zmin == b.zmin && a.zmax == b.zmax && a.angle == b.angle && a.at.latitude == b.at.latitude && a.at.longitude == b.at.longitude
        }
    }

    static let nameSpacing = 380.0                            // points between two names on one line
    static let nameLength = 34.0                              // about as long as "Q822" is drawn

    /// Where to print a line's name: at its middle and every `nameSpacing` points either way, turned along the line and never
    /// upside down. The places depend only on the line and the zoom level, so panning does not move them, and
    /// zooming in one level keeps them and adds one between each two (except across 11 to 12, where the scale changes).
    static func names(along line: [CLLocationCoordinate2D], in box: BBox, levels: ClosedRange<Int>) -> [Name] {
        let t = Track(line)
        guard t.pts.count >= 2 else { return [] }
        var out: [Name] = []
        for level in levels {
            let scale = points(level: level, latitude: t.latitude)
            guard t.length * scale >= nameLength else { continue }                               // the name would hang over the ends
            let step = nameSpacing / scale, half = nameLength / 2 / scale, n = Int((t.length / 2 - half) / step)
            for k in -max(n, 0)...max(n, 0) {                                                    // bounded by the line's length
                let s = t.length / 2 + Double(k) * step
                let c = Track.coordinate(t.point(at: s))
                guard c.latitude >= box.minLat, c.latitude <= box.maxLat, c.longitude >= box.minLon, c.longitude <= box.maxLon else { continue }
                let a = t.point(at: max(s - half, 0)), b = t.point(at: min(s + half, t.length))
                out.append(Name(zmin: level == levels.lowerBound ? 0 : level, zmax: level == levels.upperBound ? 99 : level + 1,
                                at: c, angle: upright(atan2(Double(b.y - a.y), Double(b.x - a.x)) * 180 / .pi)))
            }
        }
        return out
    }

    /// The same direction, turned to read left to right: above -90 and up to 90.
    static func upright(_ degrees: Double) -> Double {
        var a = degrees.truncatingRemainder(dividingBy: 180)
        if a > 90 { a -= 180 } else if a <= -90 { a += 180 }
        return a
    }

    // MARK: zoom 11 to 12

    /// Between zoom 11 and 12 the engine draws a mix of the globe and the flat map, but its conversions between a place and
    /// a screen point use the globe alone, up to 58 pt off at latitude 39. This is the point that is drawn. It holds for a
    /// level map with north up; the engine's own answer is used for any other.
    static func drawn(globe: CGPoint, flat: CGPoint, zoom: Double) -> CGPoint {
        let t = min(max(12 - zoom, 0), 1)
        return CGPoint(x: Double(flat.x) * (1 - t) + Double(globe.x) * t, y: Double(flat.y) * (1 - t) + Double(globe.y) * t)
    }

    /// The flat map's point for a place, `middle` being where `center` is on the screen.
    static func flat(_ c: CLLocationCoordinate2D, center: CLLocationCoordinate2D, middle: CGPoint, zoom: Double) -> CGPoint {
        let world = 512 * pow(2, zoom)
        func y(_ lat: Double) -> Double { asinh(tan(min(max(lat, -85), 85) * .pi / 180)) / (2 * .pi) }
        let dx = (c.longitude - center.longitude).remainder(dividingBy: 360) / 360
        return CGPoint(x: Double(middle.x) + dx * world, y: Double(middle.y) - (y(c.latitude) - y(center.latitude)) * world)
    }

    /// The place drawn at `point`: `project` is tried and corrected until it lands there.
    static func place(at point: CGPoint, start: CLLocationCoordinate2D, zoom: Double,
                      project: (CLLocationCoordinate2D) -> CGPoint) -> CLLocationCoordinate2D {
        var c = start
        let t = min(max(12 - zoom, 0), 1)
        let world = 512 * pow(2, zoom) * ((1 - t) + t * pow(max(cos(start.latitude * .pi / 180), 0.05), t))
        for _ in 0..<12 {
            guard c.latitude.isFinite, c.longitude.isFinite, abs(c.latitude) < 85 else { return start }
            let p = project(c), dx = Double(point.x - p.x), dy = Double(point.y - p.y)
            if hypot(dx, dy) < 0.01 { break }
            c.longitude += dx / world * 360
            c.latitude -= dy / world * 360 * cos(c.latitude * .pi / 180)
        }
        return c
    }

    // MARK: check

    /// Everything in a style that the engine would draw at the flat place. Empty is right.
    static func flatDrawn(_ layers: [MLNStyleLayer]) -> [String] {
        func value(_ e: NSExpression?) -> String? {
            guard let e, e.expressionType == .constantValue, let v = e.constantValue else { return nil }
            return "\(v)"
        }
        func isSet(_ e: NSExpression?) -> Bool {               // the engine answers "" or an empty list for what was never set
            guard let e else { return false }
            if e.expressionType == .aggregate, let list = e.collection as? [Any] { return !list.isEmpty }
            guard e.expressionType == .constantValue else { return true }
            if let list = e.constantValue as? [Any] { return !list.isEmpty }
            return e.constantValue != nil && value(e) != ""
        }
        var bad: [String] = []
        for layer in layers {
            let id = layer.identifier
            switch layer {
            case let l as MLNLineStyleLayer:
                if isSet(l.lineDashPattern) { bad.append("\(id): dash pattern") }
                if isSet(l.linePattern) { bad.append("\(id): line pattern") }
                if isSet(l.lineGradient) { bad.append("\(id): gradient") }
            case let l as MLNFillStyleLayer:
                if isSet(l.fillPattern) { bad.append("\(id): fill pattern") }
                if value(l.fillAntialiased) != "0" && value(l.fillAntialiased) != "false" { bad.append("\(id): fill edge") }
            case let l as MLNSymbolStyleLayer:
                func flat(_ e: NSExpression?) -> Bool { (value(e)?.lowercased() ?? "") == "map" }
                func lies(_ rotation: NSExpression?, _ pitch: NSExpression?) -> Bool {
                    flat(pitch) || (flat(rotation) && (value(pitch)?.lowercased() ?? "auto").contains("auto"))
                }
                if isSet(l.symbolPlacement), let p = value(l.symbolPlacement)?.lowercased(), p.contains("line") { bad.append("\(id): along a line") }
                if lies(l.iconRotationAlignment, l.iconPitchAlignment) { bad.append("\(id): icon flat on the map") }
                if lies(l.textRotationAlignment, l.textPitchAlignment) { bad.append("\(id): text flat on the map") }
                if isSet(l.textVariableAnchor) || isSet(l.textVariableAnchorOffset) { bad.append("\(id): variable anchor") }
            case is MLNRasterStyleLayer: break
            case let l as MLNBackgroundStyleLayer:
                if isSet(l.backgroundPattern) { bad.append("\(id): background pattern") }
            default: bad.append("\(id): \(type(of: layer))")
            }
        }
        return bad
    }
}

extension MLNStyle {
    /// Every band's copy of a layer that `GlobeOverlay.Banded` made.
    func lines(_ id: String) -> [MLNLineStyleLayer] { GlobeOverlay.names(id).compactMap { layer(withIdentifier: $0) as? MLNLineStyleLayer } }
    func fills(_ id: String) -> [MLNFillStyleLayer] { GlobeOverlay.names(id).compactMap { layer(withIdentifier: $0) as? MLNFillStyleLayer } }

    /// Hands `shapes` to every band of a source; dashes only to the bands whose zoom levels they are for. Does nothing on the
    /// bare style the map starts with, which has no sources yet: everything is applied again when ours has loaded.
    func setShapes(_ shapes: [MLNShape], on id: String) {
        let split = GlobeOverlay.bands.dropFirst().contains { source(withIdentifier: id + $0.suffix) != nil }   // not on the flat map
        for b in GlobeOverlay.bands {
            guard let src = source(withIdentifier: id + b.suffix) as? MLNShapeSource else { continue }
            let mine = !split ? shapes : shapes.filter { s in
                guard let at = (s as? MLNFeature)?.attributes, let lo = at["zmin"] as? Int, let hi = at["zmax"] as? Int else { return true }
                return b.shows(zmin: lo, zmax: hi)
            }
            src.shape = mine.isEmpty ? nil : MLNShapeCollectionFeature(shapes: mine)
        }
    }
}

extension MLNMapView {
    private var mixesGlobeAndFlat: Bool { zoomLevel > 11 && zoomLevel < 12 && abs(direction.remainder(dividingBy: 360)) < 0.5 && camera.pitch < 0.5 }

    /// `convert(_:toPointTo:)`, right between zoom 11 and 12 on the globe too.
    func drawnPoint(for c: CLLocationCoordinate2D, onGlobe: Bool, in view: UIView? = nil) -> CGPoint {
        let globe = convert(c, toPointTo: view ?? self)
        guard onGlobe, mixesGlobeAndFlat else { return globe }
        let mid = centerCoordinate
        return GlobeOverlay.drawn(globe: globe, flat: GlobeOverlay.flat(c, center: mid, middle: convert(mid, toPointTo: view ?? self), zoom: zoomLevel),
                                  zoom: zoomLevel)
    }

    /// `convert(_:toCoordinateFrom:)`, right between zoom 11 and 12 on the globe too.
    func drawnCoordinate(at p: CGPoint, onGlobe: Bool) -> CLLocationCoordinate2D {
        let start = convert(p, toCoordinateFrom: self)
        guard onGlobe, mixesGlobeAndFlat else { return start }
        return GlobeOverlay.place(at: p, start: start, zoom: zoomLevel) { drawnPoint(for: $0, onGlobe: true) }
    }
}
