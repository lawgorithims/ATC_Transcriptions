import Foundation

/// An axis-aligned lat/lon box — the map's visible region (plus a margin) used to pull only the
/// nearby navaids/airports and controlled-airspace outlines worth drawing. MapKit-free on purpose so
/// `NavDatabase` stays a pure data layer (the map builds the box from its `MKCoordinateRegion`).
struct BBox {
    let minLat, minLon, maxLat, maxLon: Double
    func contains(lat: Double, lon: Double) -> Bool {
        lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon
    }
    func intersects(_ o: BBox) -> Bool {
        minLat <= o.maxLat && maxLat >= o.minLat && minLon <= o.maxLon && maxLon >= o.minLon
    }
    var centerLat: Double { (minLat + maxLat) / 2 }
    var centerLon: Double { (minLon + maxLon) / 2 }
}

/// A bundled navaid / airport plotted for map context (not necessarily on the filed route).
struct NavPoint: Identifiable {
    let ident: String
    let coord: Coord
    let kind: RouteKind
    var id: String { "\(ident)|\(coord.lat)|\(coord.lon)" }
}

/// A lateral controlled-airspace outline — FAA NASR Class B/C/D (see `Tools/build_airspace_db.py`) plus
/// special-use airspace merged in by `Tools/build_sua.py` (R/P/W/A/MOA + National Defense TFR areas).
/// `rings` are the polygon boundaries (an airspace can be several concentric shelves); `floorFt`/
/// `ceilingFt` are the raw NASR values when numeric.
struct Airspace: Identifiable {
    let id: Int
    let cls: String        // "B"|"C"|"D", or special use: "R"|"P"|"W"|"A"|"MOA"|"TFR"
    let name: String
    let floorFt: Int?
    let ceilingFt: Int?
    let bb: BBox
    let rings: [[Coord]]
    /// The limits in feet above the GROUND, when the FAA publishes them that way; nil means sea level.
    var floorAGLFt: Int? = nil
    var ceilingAGLFt: Int? = nil

    /// The floor and ceiling as shown to the pilot, with what they are measured from. The FAA's data has a dozen areas
    /// whose ceiling is "0 above the surface": no ceiling is stated there, so none is claimed.
    var floorLimit: (ft: Int?, agl: Bool) { (floorAGLFt ?? floorFt, floorAGLFt != nil) }
    var ceilingLimit: (ft: Int?, agl: Bool) {
        if let agl = ceilingAGLFt { return (agl, true) }
        return (ceilingFt.flatMap { $0 > 0 ? $0 : nil }, false)
    }
}

/// Resolves a route identifier (VOR, RNAV/GPS fix, or airport) to a coordinate from the bundled
/// `nav_coords.json` table (built by `Tools/build_nav_db.py` from OurAirports + FAA NASR — see that
/// script for provenance). Identifiers aren't globally unique, so each maps to a LIST of candidate
/// coordinates `[lat, lon, kind]` (kind: 0=airport, 1=navaid, 2=fix) and `resolve(_:near:)` picks the
/// one nearest a reference point (the previous resolved leg), so a filed route walks the intended
/// chain of same-named fixes. Also serves the map's context layers: `nearby(_:)` (navaids/airports in
/// view) and `airspaces(intersecting:)` (Class B/C/D + special-use outlines from `airspace.json`).
///
/// Both tables load lazily on first access — keep that OFF the app-launch / main-render path (callers
/// force the parse on a background task before rendering; see `RouteMapSheet.buildRoute`). Airports
/// still resolve via the small curated `AirportCoordinates` first; this is the fallback plus the sole
/// source of navaids/fixes.
enum NavDatabase {
    /// ident → candidate `[lat, lon, kind]` triples.
    private static let table: [String: [[Double]]] = load()

    /// Every candidate coordinate for an ident (empty when unknown).
    static func candidates(_ ident: String) -> [Coord] {
        let key = ident.trimmingCharacters(in: .whitespaces).uppercased()
        return (table[key] ?? []).compactMap { $0.count >= 2 ? Coord(lat: $0[0], lon: $0[1]) : nil }
    }

    /// The candidate nearest `near`, or the first one when `near` is nil / there's a single candidate.
    static func resolve(_ ident: String, near: Coord?) -> Coord? {
        let cands = candidates(ident)
        guard let near, cands.count > 1 else { return cands.first }
        return cands.min { squaredDistance($0, near) < squaredDistance($1, near) }
    }

    /// Idents beginning with `prefix`, for the map search box — one point per ident, exact match first
    /// then shortest ident. Scans the full table; call off-main (debounced) like `nearby`.
    static func search(prefix: String, limit: Int = 30) -> [NavPoint] {
        let q = prefix.trimmingCharacters(in: .whitespaces).uppercased()
        guard !q.isEmpty else { return [] }
        var out: [NavPoint] = []
        for (ident, cands) in table where ident.hasPrefix(q) {
            guard let c = cands.first, c.count >= 3 else { continue }
            out.append(NavPoint(ident: ident, coord: Coord(lat: c[0], lon: c[1]), kind: kind(forCode: code(c[2]))))
        }
        out.sort { ($0.ident == q ? 0 : 1, $0.ident.count, $0.ident) < ($1.ident == q ? 0 : 1, $1.ident.count, $1.ident) }
        return Array(out.prefix(limit))
    }

    /// Kind code (0=airport, 1=navaid, 2=fix) → its on-chart role.
    static func kind(forCode t: Int) -> RouteKind {
        switch t {
        case 0:  return .airport
        case 1:  return .vor
        default: return .waypoint
        }
    }

    /// A stored kind code, with anything unreadable taken as a plain fix.
    private static func code(_ v: Double) -> Int { Int(exactly: v) ?? 2 }

    /// Nav points whose coordinate falls in `region`, for map context. Scans the full table (~90k idents)
    /// — call once off-main per settled region, not per camera frame. `types` filters by kind code
    /// (0=airport, 1=navaid, 2=fix). The default omits fixes (too dense for a regional view); the map
    /// requests type 2 only when zoomed in close, with its own budget. When more than `limit` fall in
    /// view, keeps the ones nearest the region centre.
    static func nearby(_ region: BBox, types: Set<Int> = [0, 1], limit: Int = 160) -> [NavPoint] {
        var out: [NavPoint] = []
        for (ident, cands) in table {
            for c in cands where c.count >= 3 {
                let t = code(c[2])
                if types.contains(t), region.contains(lat: c[0], lon: c[1]) {
                    out.append(NavPoint(ident: ident, coord: Coord(lat: c[0], lon: c[1]), kind: kind(forCode: t)))
                }
            }
        }
        if out.count > limit {
            let clat = region.centerLat, clon = region.centerLon
            out.sort { squaredDistance($0.coord, Coord(lat: clat, lon: clon))
                     < squaredDistance($1.coord, Coord(lat: clat, lon: clon)) }
            out = Array(out.prefix(limit))
        }
        return out
    }

    /// Controlled-airspace + special-use outlines (Class B/C/D, R/P/W/A/MOA/TFR) overlapping `region`.
    static func airspaces(intersecting region: BBox) -> [Airspace] {
        airspaceTable.filter { $0.bb.intersects(region) }
    }

    /// Cheap equirectangular squared distance — accurate enough to pick the nearest of a few
    /// candidates (longitude degrees shrink with latitude, so scale them by cos(lat)).
    private static func squaredDistance(_ a: Coord, _ b: Coord) -> Double {
        let dLat = a.lat - b.lat
        let dLon = (a.lon - b.lon) * cos(b.lat * .pi / 180)
        return dLat * dLat + dLon * dLon
    }

    /// Test seam / lazy-load probe: bundled ident count (0 when the resource is missing).
    static var count: Int { table.count }

    /// Test seam: the bundled idents carrying at least one entry of `kind` (0=airport, 1=navaid,
    /// 2=fix). Partitioned by kind because some idents carry both an airport and a navaid entry —
    /// `NavDataPairingTests` compares these against the metadata tables, and comparing whole-file
    /// ident sets would compare the wrong things.
    static func idents(ofKind kind: Int) -> Set<String> {
        var out = Set<String>()
        for (ident, entries) in table where entries.contains(where: { $0.count >= 3 && code($0[2]) == kind }) {
            out.insert(ident)
        }
        return out
    }
    /// Test seam: bundled airspace-feature count (0 when the resource is missing).
    static var airspaceCount: Int { airspaceTable.count }

    private static func load() -> [String: [[Double]]] {
        let url = Bundle.main.url(forResource: "nav_coords", withExtension: "json", subdirectory: "nav")
            ?? Bundle.main.url(forResource: "nav_coords", withExtension: "json")
        guard let url, let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: [[Double]]].self, from: data) else { return [:] }
        return dict
    }

    private static let airspaceTable: [Airspace] = loadAirspace()

    /// Force the lazy table so `airspaceProvenance` is populated. The provenance is a side effect of
    /// decoding, so asking for it before anything has touched airspace would otherwise report
    /// `.unknown` on a perfectly well-dated file — and the currency sweep runs at launch, before the
    /// map has drawn a single airspace ring.
    static func primeAirspaceProvenance() { _ = airspaceTable }

    private static func isoDay(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        let f = DateFormatter()
        f.calendar = cal; f.timeZone = cal.timeZone
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        // NASR airspace changes at 0901Z like the rest of the 28-day chain.
        return f.date(from: s).map { $0.addingTimeInterval(9 * 3600 + 60) }
    }

    private struct AirspaceDTO: Decodable {
        let c: String; let n: String; let lo: Int?; let hi: Int?
        let bb: [Double]; let r: [[[Double]]]
        let lr: Int?, hr: Int?                           // feet above ground; absent from older files
    }

    /// Where the airspace came from and when it stops being current.
    ///
    /// The file used to be a BARE ARRAY with no dates at all, so these 2,829 Class B/C/D and SUA
    /// features were the one aeronautical dataset the currency sweep could not see. Undated is not
    /// current, and from inside the app the two look identical.
    ///
    /// `.unknown` for a file that predates the stamp, which `DataCurrencyBadge` renders as "Undated"
    /// rather than as a reassuring "Current" — the same stance `CIFP.provenance` takes.
    static private(set) var airspaceProvenance: DataProvenance = .unknown

    private struct AirspaceDoc: Decodable {
        let cycle: String?
        let from: String?
        let to: String?
        let sua_fetched: String?
        let features: [AirspaceDTO]
    }

    private static func loadAirspace() -> [Airspace] {
        // A cycle built on the device when one is installed, else the bundled file; read once per launch.
        guard let url = NavDataUpdate.activeURL(.airspace), let data = try? Data(contentsOf: url) else { return [] }
        // Both shapes: the dated document, and the legacy bare array. A device that has not taken the
        // rebuild must keep its airspace rather than lose the layer to a decode failure.
        let dtos: [AirspaceDTO]
        if let doc = try? JSONDecoder().decode(AirspaceDoc.self, from: data) {
            dtos = doc.features
            if let c = doc.cycle, !c.isEmpty,
               let eff = Self.isoDay(doc.from), let exp = Self.isoDay(doc.to) {
                airspaceProvenance = DataProvenance(source: "FAA NASR class airspace + SUA",
                                                    cycle: c, effective: eff, expires: exp,
                                                    ingestedAt: Self.isoDay(doc.sua_fetched))
            }
        } else if let bare = try? JSONDecoder().decode([AirspaceDTO].self, from: data) {
            dtos = bare                      // legacy: stays `.unknown`, i.e. reported as Undated
        } else {
            return []
        }
        return dtos.enumerated().compactMap { i, d -> Airspace? in
            guard d.bb.count == 4 else { return nil }
            let rings = d.r
                .map { ring in ring.compactMap { $0.count == 2 ? Coord(lat: $0[0], lon: $0[1]) : nil } }
                .filter { $0.count >= 3 }
            guard !rings.isEmpty else { return nil }
            return Airspace(id: i, cls: d.c, name: d.n, floorFt: d.lo, ceilingFt: d.hi,
                            bb: BBox(minLat: d.bb[0], minLon: d.bb[1], maxLat: d.bb[2], maxLon: d.bb[3]),
                            rings: rings, floorAGLFt: d.lr, ceilingAGLFt: d.hr)
        }
    }
}
