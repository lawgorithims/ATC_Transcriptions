import SwiftUI
import Combine
import MapKit
import CoreLocation
import SQLite3
import UIKit

// MARK: - Local MBTiles reader

/// Reads XYZ tiles straight out of a local MBTiles (SQLite) file — the **offline** chart source, so
/// the chart works in the cockpit with no signal. MBTiles store rows in TMS (y from the bottom), so
/// we flip the incoming XYZ y. Opened read-only + full-mutex so MapKit's concurrent tile loads are
/// safe on the one connection. Built by `charts/build_chart.sh`; distributed via the HuggingFace
/// dataset `SingularityUS/faa-charts` and cached on-device.
final class MBTilesReader {
    private var db: OpaquePointer?
    let format: String
    let minZoom: Int
    let maxZoom: Int
    let bounds: MKMapRect
    /// Stable per-pack id (the .mbtiles filename) — the shared tile cache keys on this, so a pack
    /// that is evicted and later re-opened reuses its already-decoded tiles instead of re-fetching.
    let packID: String
    /// The pack's whole `metadata` table. Chart packs only need format/zoom/bounds, which are
    /// promoted to their own properties above, but a pack can carry its own keys — the LZ fact
    /// packs record `lz_schema`, the plane order and per-source vintages there, and refusing to
    /// mount a pack whose schema the decoder does not know is what stops a future format change
    /// from being read as garbage.
    let metadata: [String: String]

    init?(path: String) {
        packID = (path as NSString).lastPathComponent
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if db != nil { sqlite3_close(db) }
            return nil
        }
        var meta: [String: String] = [:]
        var st: OpaquePointer?
        if sqlite3_prepare_v2(db, "select name,value from metadata", -1, &st, nil) == SQLITE_OK {
            while sqlite3_step(st) == SQLITE_ROW {
                if let k = sqlite3_column_text(st, 0), let v = sqlite3_column_text(st, 1) {
                    meta[String(cString: k)] = String(cString: v)
                }
            }
        }
        sqlite3_finalize(st)
        metadata = meta
        format = (meta["format"] ?? "png").lowercased()
        minZoom = Int(meta["minzoom"] ?? "") ?? 0
        maxZoom = Int(meta["maxzoom"] ?? "") ?? 16
        if let b = meta["bounds"]?.split(separator: ",").compactMap({ Double($0) }), b.count == 4 {
            let sw = MKMapPoint(CLLocationCoordinate2D(latitude: b[1], longitude: b[0]))
            let ne = MKMapPoint(CLLocationCoordinate2D(latitude: b[3], longitude: b[2]))
            bounds = MKMapRect(x: min(sw.x, ne.x), y: min(sw.y, ne.y),
                               width: abs(ne.x - sw.x), height: abs(ne.y - sw.y))
        } else {
            bounds = .world
        }
    }

    /// Integrity check used after a download — a truncated-but-openable SQLite has no tile rows.
    var hasTiles: Bool {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "select 1 from tiles limit 1", -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW
    }

    func tileData(z: Int, x: Int, y: Int) -> Data? {
        let tmsY = (1 << z) - 1 - y
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db,
              "select tile_data from tiles where zoom_level=? and tile_column=? and tile_row=?",
              -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int(st, 1, Int32(z)); sqlite3_bind_int(st, 2, Int32(x)); sqlite3_bind_int(st, 3, Int32(tmsY))
        guard sqlite3_step(st) == SQLITE_ROW, let blob = sqlite3_column_blob(st, 0) else { return nil }
        return Data(bytes: blob, count: Int(sqlite3_column_bytes(st, 0)))
    }

    /// The deepest level read by `tileExtent`: every bundled base is dense there, and the scan stays under ~250 rows.
    static let extentZoom = 6

    /// The box this pack really has tiles in, in degrees, or nil when it has none at that level. A pack's declared
    /// bounds can be far wider (the national bases say "the whole world"). A pack on both sides of the 180th
    /// meridian (Guam and the western Aleutians) gets a box that crosses it, with `west` below -180. The full width
    /// would make the map ask for every empty tile between Guam and the East Coast each time the country is in view.
    func tileExtent() -> (west: Double, south: Double, east: Double, north: Double)? {
        let z = min(max(Self.extentZoom, minZoom), maxZoom)
        assert(z >= 0 && z <= 24, "tileExtent: out-of-range zoom")
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "select tile_column,min(tile_row),max(tile_row) from tiles where zoom_level=? group by 1 order by 1",
                                 -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int(st, 1, Int32(z))
        var cols: [Int] = [], low = Int.max, high = Int.min
        while cols.count < 1 << z, sqlite3_step(st) == SQLITE_ROW {      // at most one row per column
            cols.append(Int(sqlite3_column_int(st, 0)))
            low = min(low, Int(sqlite3_column_int(st, 1))); high = max(high, Int(sqlite3_column_int(st, 2)))
        }
        guard let span = Self.columnSpan(cols, of: 1 << z) else { return nil }
        let n = Double(1 << z)
        /// Latitude of a row edge counted from the south (MBTiles stores rows south to north).
        func lat(_ edge: Int) -> Double { atan(sinh(.pi * (2 * Double(edge) / n - 1))) * 180 / .pi }
        let box = (west: Double(span.first) / n * 360 - 180, south: lat(low), east: Double(span.last + 1) / n * 360 - 180, north: lat(high + 1))
        assert(box.west < box.east && box.south < box.north, "tileExtent: inverted box")
        return box
    }

    /// The shortest run of columns that holds all of `cols` (sorted), going around the world if that is shorter.
    /// `first` is negative when the run starts west of the 180th meridian.
    static func columnSpan(_ cols: [Int], of n: Int) -> (first: Int, last: Int)? {
        guard let first = cols.first, let last = cols.last else { return nil }
        var best = (first: first, last: last)
        for (a, b) in zip(cols, cols.dropFirst()) where a + n - b < best.last - best.first { best = (first: b - n, last: a) }
        return best
    }

    /// How many tiles this pack holds at one zoom. A pack may legitimately be SPARSE at its DEEPEST
    /// level — the terrain relief carries z10 only where there is terrain worth the bytes — but every
    /// shallower level must stay dense, or a dropped deep tile walks up into a second hole instead of a
    /// smooth parent. Exists so that invariant can be asserted against the shipped pack rather than
    /// assumed. Read-only; a missing DB answers 0.
    func tileCount(z: Int) -> Int {
        assert(z >= 0 && z <= 24, "tileCount: out-of-range zoom")
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "select count(*) from tiles where zoom_level=?", -1, &st, nil) == SQLITE_OK
        else { return 0 }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int(st, 1, Int32(z))
        guard sqlite3_step(st) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(st, 0))
    }

    /// The tile-address extent actually stored at one zoom, as XYZ (`minX, maxX, minY, maxY`), or
    /// nil when the pack holds nothing there.
    ///
    /// WHY THIS EXISTS RATHER THAN JUST READING `bounds`: the metadata `bounds` is a CLAIM, and a
    /// pack whose claim disagrees with its contents makes any bounds-based skip silently drop real
    /// data. The stored addresses are the ground truth. One indexed MIN/MAX query, run once at
    /// mount. Rows come back in TMS (the MBTiles spec) and are flipped to XYZ here, matching
    /// `tileData` above — getting that backwards mirrors the extent north-for-south, which is
    /// exactly the class of silent error the packer's own docs warn about.
    func tileExtent(z: Int) -> (minX: Int, maxX: Int, minY: Int, maxY: Int)? {
        assert(z >= 0 && z <= 24, "tileExtent: out-of-range zoom")
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
              select min(tile_column), max(tile_column), min(tile_row), max(tile_row)
              from tiles where zoom_level=?
              """, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int(st, 1, Int32(z))
        guard sqlite3_step(st) == SQLITE_ROW else { return nil }
        guard sqlite3_column_type(st, 0) != SQLITE_NULL else { return nil }   // no rows at this zoom
        let minX = Int(sqlite3_column_int(st, 0)), maxX = Int(sqlite3_column_int(st, 1))
        let minRow = Int(sqlite3_column_int(st, 2)), maxRow = Int(sqlite3_column_int(st, 3))
        let top = (1 << z) - 1
        assert(minX <= maxX && minRow <= maxRow, "tileExtent: inverted extent")
        return (minX: minX, maxX: maxX, minY: top - maxRow, maxY: top - minRow)
    }

    deinit { if db != nil { sqlite3_close(db) } }
}

/// Feeds tiles from an `MBTilesReader` into MapKit. MapKit renders PNG/JPEG tile data natively; WEBP
/// (which our packs use — ~10× smaller) is transcoded to PNG per tile via `UIImage`.
final class MBTilesTileOverlay: MKTileOverlay {
    private let reader: MBTilesReader
    private let transcode: Bool
    /// How many zoom levels past the pack's own max we keep drawing by upscaling (Issue 1 — overzoom).
    /// Without this, MapKit stops requesting tiles above `reader.maxZoom` and the chart vanishes to the
    /// bare Apple base map when you zoom in past the data. 5 levels keeps the sectional/IFR chart
    /// visible (progressively softer) all the way in.
    static let overzoomLevels = 5

    /// SHARED, process-wide cache of ready-to-render tile PNGs, keyed "packID/z/x/y" (L11 + Issue 2).
    /// Shared (not per-overlay) so a pack that is evicted on a fast pan and re-opened when you pan back
    /// reuses its decoded tiles instantly instead of re-decoding/re-upscaling — killing the re-tile
    /// flicker. NSCache is thread-safe for MapKit's background tile queues and self-evicts under
    /// memory pressure; the single global budget bounds memory regardless of how many packs are mounted.
    private static let tileCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.totalCostLimit = 128 * 1024 * 1024   // ~128 MB of decoded tiles across all packs
        return c
    }()

    /// WebP → PNG transcode is a per-tile CPU cost (decode + re-encode) — it was the map's biggest
    /// remaining per-tile burn. Native pass-through (MapKit decodes WebP via ImageIO, iOS 14+) is now
    /// DEFAULT ON — A/B verified tile-identical in the sim. Because there's no per-tile render-failure
    /// callback (a wrong guess = invisible charts), a persisted "compatibility chart rendering" escape
    /// hatch (`atc.chartCompat`, surfaced on the Downloads page) forces the old transcode path; the
    /// `--webp-transcode` QA arg does the same for A/B runs.
    static var webpNativePassthrough: Bool {
        if ProcessInfo.processInfo.arguments.contains("--webp-transcode") { return false }
        return !UserDefaults.standard.bool(forKey: "atc.chartCompat")
    }

    /// Whether a tile of `format` needs the WebP→PNG transcode. Pure so it's unit-testable.
    static func shouldTranscode(format: String, nativePassthrough: Bool) -> Bool {
        format == "webp" && !nativePassthrough
    }

    init(reader: MBTilesReader, replacesBase: Bool = false) {
        self.reader = reader
        self.transcode = Self.shouldTranscode(format: reader.format, nativePassthrough: Self.webpNativePassthrough)
        super.init(urlTemplate: nil)
        // "Live map background" OFF → the FAA raster REPLACES the Apple base: MapKit stops fetching +
        // rendering the base tiles underneath entirely (a real network/GPU saving), instead of the old
        // behavior of tearing the whole map down (which wrongly took the FAA chart with it).
        canReplaceMapContent = replacesBase
        tileSize = CGSize(width: 256, height: 256)
        minimumZ = reader.minZoom
        maximumZ = min(reader.maxZoom + Self.overzoomLevels, 22)
    }

    /// Constrain the base-map replacement to what this pack actually covers. Without this, MKTileOverlay's
    /// default boundingMapRect is the WHOLE WORLD, so with `canReplaceMapContent` on (the battery default)
    /// mounting any pack suppresses the Apple base EVERYWHERE — leaving the map blank outside the pack's
    /// region and below its min zoom. Scoping it to `reader.bounds` means the base still fills the fringe,
    /// so the user never loses the whole map (the exact bug they reported for the background toggle).
    override var boundingMapRect: MKMapRect { reader.bounds }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        // Fast reject: this pack covers only its own region, but with many packs mounted (Issue 2)
        // MapKit asks every overlay for every visible tile. Skip a SQLite hit for tiles outside our
        // bounds so the non-matching packs stay O(1).
        guard Self.tileRect(z: path.z, x: path.x, y: path.y).intersects(reader.bounds) else {
            result(nil, nil); return
        }
        // Mode is part of the key: native passthrough caches raw WebP bytes, compat caches transcoded
        // PNG bytes. Without the mode tag, flipping the compatibility toggle would serve the other mode's
        // stale bytes out of the process-wide cache until eviction.
        let key = "\(reader.packID)/\(transcode ? "t" : "n")/\(path.z)/\(path.x)/\(path.y)" as NSString
        if let hit = Self.tileCache.object(forKey: key) { result(hit as Data, nil); return }

        let data: Data?
        if path.z <= reader.maxZoom {
            if let raw = reader.tileData(z: path.z, x: path.x, y: path.y) {
                data = transcode ? (UIImage(data: raw)?.pngData() ?? raw) : raw   // MapKit renders PNG/JPEG natively
            } else {
                data = nil
            }
        } else {
            data = overzoomedTile(z: path.z, x: path.x, y: path.y)   // upscale the deepest available tile
        }
        if let data {
            Self.tileCache.setObject(data as NSData, forKey: key, cost: data.count)
            result(data, nil)
        } else {
            result(nil, nil)
        }
    }

    /// Zoomed in past the pack's data: take the deepest ancestor tile that DOES exist, crop the
    /// sub-region this tile covers, and scale it up to 256×256 (Issue 1). Bounded to `overzoomLevels`.
    private func overzoomedTile(z: Int, x: Int, y: Int) -> Data? {
        let src = Self.overzoomSource(z: z, x: x, y: y, maxZoom: reader.maxZoom)
        guard let src, let raw = reader.tileData(z: reader.maxZoom, x: src.ax, y: src.ay),
              let img = UIImage(data: raw) else { return nil }
        let tile: CGFloat = 256
        let fmt = UIGraphicsImageRendererFormat.default(); fmt.scale = 1; fmt.opaque = false
        let out = UIGraphicsImageRenderer(size: CGSize(width: tile, height: tile), format: fmt).image { _ in
            // Draw the whole source scaled so its (ox, oy, sub, sub) sub-rect fills the 256×256 output.
            let draw = tile / CGFloat(src.sub)                      // == scale factor
            let size = CGSize(width: img.size.width * draw, height: img.size.height * draw)
            img.draw(in: CGRect(x: -CGFloat(src.ox) * draw, y: -CGFloat(src.oy) * draw,
                                width: size.width, height: size.height))
        }
        return out.pngData()
    }

    /// Pure overzoom math (unit-tested): which ancestor tile at `maxZoom` a deeper (z,x,y) tile falls
    /// in, and the sub-rectangle (in the source's 256-pt space) it covers. Returns nil if not deeper.
    static func overzoomSource(z: Int, x: Int, y: Int, maxZoom: Int) -> (ax: Int, ay: Int, sub: Double, ox: Double, oy: Double)? {
        let dz = z - maxZoom
        guard dz > 0, dz <= overzoomLevels + 2 else { return nil }
        let scale = 1 << dz                                         // tiles per ancestor edge
        let sub = 256.0 / Double(scale)                            // sub-tile size in source pixels
        return (ax: x >> dz, ay: y >> dz, sub: sub,
                ox: Double(x % scale) * sub, oy: Double(y % scale) * sub)
    }

    /// Where a MISSING tile's nearest available ancestor is, and which quadrant of it to magnify.
    ///
    /// Distinct from `overzoomSource`, which answers the different question of a request BEYOND the
    /// pack's declared depth. This one is for a SPARSE pack: the tile is inside the declared range and
    /// simply is not there, because the terrain relief only carries its deepest level where the terrain
    /// warrants the bytes. Pure so the index arithmetic can be pinned by a test — an off-by-one here
    /// draws the wrong piece of the wrong parent, which reads as terrain in the wrong place.
    static func ancestorSource(z: Int, x: Int, y: Int, step: Int) -> (ax: Int, ay: Int, ox: Int, oy: Int)? {
        guard step > 0, step <= 8, z - step >= 0 else { return nil }
        let scale = 1 << step                                       // tiles per ancestor edge
        assert(scale > 0, "ancestorSource: degenerate step")
        return (ax: x >> step, ay: y >> step, ox: x % scale, oy: y % scale)
    }

    /// The MKMapRect a tile path covers — used for the fast out-of-bounds reject.
    static func tileRect(z: Int, x: Int, y: Int) -> MKMapRect {
        let side = MKMapSize.world.width / Double(1 << z)
        return MKMapRect(x: Double(x) * side, y: Double(y) * side, width: side, height: side)
    }
}

// MARK: - Catalog (manifest of all packs) + layers

/// The manifest of every published chart pack (built by `charts/build_all_packs.sh`), fetched once
/// from HuggingFace. Each entry carries its geographic bounds so the app can pick the packs a route
/// crosses — or the packs under wherever you've panned — and download only those.
struct ChartCatalog: Decodable {
    let cycle: String
    let sectional: [Entry]
    let ifrLow: [Entry]
    // Optional so a catalog published before IFR-high packs exist still decodes (the layer just shows
    // "no charts here" until the `ifrHigh` array lands in index.json).
    let ifrHighRaw: [Entry]?
    var ifrHigh: [Entry] { ifrHighRaw ?? [] }

    /// The next cycle, published ahead of its effective date so devices can pre-cache it. Nil until
    /// `publish_packs.py --stage-next` has run for a future cycle.
    let next: Staged?

    /// Every pack in the catalog, across all layers — what a cycle update has to work from, since the
    /// pilot's installed packs are identified by id and do not remember which layer they came from.
    var entries: [Entry] { sectional + ifrLow + ifrHigh }

    private enum CodingKeys: String, CodingKey {
        case cycle, sectional, ifrLow, next
        case ifrHighRaw = "ifrHigh"
    }

    /// Hand-written so a MALFORMED `next` BLOCK CANNOT TAKE THE CATALOG DOWN WITH IT.
    ///
    /// With the synthesized initialiser, `next` being present but unreadable — a schema the publisher
    /// changed, a truncated upload, a key renamed — throws out of the whole decode. `warm()` treats a
    /// decode failure as "no catalog", and a nil catalog means `ChartStore.load` draws NO charts at
    /// all, even though every pack is sitting on disk. A pre-cache convenience must never be able to
    /// blank the map; it is the one part of this manifest a pilot can fly without.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cycle = try c.decode(String.self, forKey: .cycle)
        sectional = try c.decode([Entry].self, forKey: .sectional)
        ifrLow = try c.decode([Entry].self, forKey: .ifrLow)
        ifrHighRaw = try c.decodeIfPresent([Entry].self, forKey: .ifrHighRaw)
        next = (try? c.decodeIfPresent(Staged.self, forKey: .next)) ?? nil
    }

    /// The catalog this device writes for itself when it compiles charts straight from the FAA
    /// (`ChartLibrary.buildFromFAA`). Same ids, bounds and tiers as the hosted one; `bytes` is the FAA download.
    init(faaCycle: String, panels: [String: ChartPanel]) {
        let all = panels.sorted { $0.key < $1.key }.compactMap { id, p -> Entry? in
            guard let b = p.bounds, b.count == 4 else { return nil }
            return Entry(id: id, bounds: b, bytes: p.bytes ?? 0, path: FAAChartSource.catalogPath(id))
        }
        cycle = faaCycle; next = nil
        sectional = all.filter { $0.path.hasPrefix("sectional/") }
        ifrLow = all.filter { $0.path.hasPrefix("ifr/") }
        ifrHighRaw = all.filter { $0.path.hasPrefix("ifrhigh/") }
    }

    private init(rolling s: Staged) {
        cycle = s.cycle; sectional = s.sectional; ifrLow = s.ifrLow; ifrHighRaw = s.ifrHighRaw; next = nil
    }

    /// This catalog as of `now`: the staged cycle's own list once that cycle is in force, else unchanged.
    ///
    /// The server may be a while promoting it, and an iPad with no signal never hears of it at all. Its packs are
    /// hosted, and may already be on the device, under the staged cycle's own names. A staged list that cannot be
    /// dated, is not newer, or is missing a layer this one has is left alone: better old and labeled than gone.
    func rolled(asOf now: Date = Date()) -> ChartCatalog {
        guard let s = next, s.isInForce(asOf: now),
              let new = Self.cycleDate(s.cycle), now >= new.addingTimeInterval(DataProvenance.cycleBoundary),
              let old = Self.cycleDate(cycle), new > old,
              s.sectional.isEmpty == sectional.isEmpty, s.ifrLow.isEmpty == ifrLow.isEmpty,
              !s.ifrHigh.isEmpty || ifrHigh.isEmpty else { return self }
        return ChartCatalog(rolling: s)
    }

    /// A cycle staged ahead of its effective date. Carries its own `effective` date rather than
    /// deriving one: the client must be able to refuse to ACTIVATE a staged pack early, and deriving
    /// the date from the cycle string would make the publisher's claim unfalsifiable.
    struct Staged: Decodable {
        let cycle: String
        let effective: String                   // ISO yyyy-MM-dd, UTC
        let sectional: [Entry]
        let ifrLow: [Entry]
        let ifrHighRaw: [Entry]?
        var ifrHigh: [Entry] { ifrHighRaw ?? [] }
        var entries: [Entry] { sectional + ifrLow + ifrHigh }

        private enum CodingKeys: String, CodingKey {
            case cycle, effective, sectional, ifrLow
            case ifrHighRaw = "ifrHigh"
        }

        /// The staged cycle's effective instant, or nil when the date is unparseable — in which case
        /// callers must treat the block as unusable rather than guessing.
        var effectiveDate: Date? {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "UTC") ?? .current
            let f = DateFormatter()
            f.calendar = cal; f.timeZone = cal.timeZone
            f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
            return f.date(from: effective)
        }

        /// Is this staged cycle in force yet? FAA charts cut over at 0901Z on the effective date, the
        /// same boundary `NavDataUpdate` uses.
        func isInForce(asOf now: Date = Date()) -> Bool {
            guard let d = effectiveDate else { return false }
            return now >= d.addingTimeInterval(9 * 3600 + 60)
        }
    }

    /// Where these packs came from and when they stop being valid.
    ///
    /// The catalog publishes only a cycle string ("05-14-2026" = the effective date). FAA raster
    /// aeronautical charts run a 56-day cycle, so the expiry is that date plus 56 days — derived, not
    /// guessed, and it reproduces the published expiry exactly (05-14 + 56 = 07-09).
    var provenance: DataProvenance {
        let eff = Self.cycleDate(cycle)
        return DataProvenance(source: "FAA raster charts (aeronav.faa.gov)", cycle: cycle,
                              effective: eff,
                              expires: eff.map { $0.addingTimeInterval(56 * 24 * 3600) },
                              ingestedAt: nil)
    }

    /// "MM-DD-YYYY" → Date (UTC). Returns nil rather than substituting a plausible date.
    static func cycleDate(_ s: String) -> Date? {
        let parts = s.split(separator: "-")
        guard parts.count == 3, let m = Int(parts[0]), let d = Int(parts[1]), let y = Int(parts[2]) else { return nil }
        var c = DateComponents(); c.year = y; c.month = m; c.day = d
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        return cal.date(from: c)
    }

    struct Entry: Decodable, Identifiable, Hashable {
        let id: String
        let bounds: [Double]        // [west, south, east, north]
        let bytes: Int
        let path: String            // e.g. "sectional/New_York_SEC.mbtiles"
        /// The file's SHA-256, lowercase. nil in a list published before it carried them, and in this device's own.
        var sha256: String? = nil

        static func == (a: Entry, b: Entry) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }

        var mapRect: MKMapRect {
            guard bounds.count == 4 else { return .world }
            let sw = MKMapPoint(CLLocationCoordinate2D(latitude: bounds[1], longitude: bounds[0]))
            let ne = MKMapPoint(CLLocationCoordinate2D(latitude: bounds[3], longitude: bounds[2]))
            return MKMapRect(x: min(sw.x, ne.x), y: min(sw.y, ne.y), width: abs(ne.x - sw.x), height: abs(ne.y - sw.y))
        }
        /// The download URL for this pack, or nil for a malformed `path` (L13). A path with spaces or
        /// other URL-reserved characters falls back to percent-encoding; only genuinely un-encodable
        /// input yields nil — which routes through the existing pack-unavailable path (no crash).
        var remote: URL? {
            let raw = "\(ChartCatalog.base)/\(path)"
            return URL(string: raw) ?? raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init)
        }

        /// The folder the pack sits in, which names its family: "sectional", "ifr" or "ifrhigh". Read from the
        /// file's own folder and not from the start of the path: the server moved every pack under
        /// `c/<cycle>/` once, and a build that looked at the start took all of them for the top tier.
        var family: String { path.split(separator: "/").dropLast().last.map(String.init) ?? "" }

        /// Which tier this pack belongs to. The families are the `FAMILIES` table of `charts/publish_packs.py`.
        ///
        /// ⚠️ AN UNKNOWN FAMILY REQUIRES THE TOP TIER, and asserts. This is the safe polarity for a
        /// download gate: over-gating a new layer is loud and instantly reported ("I'm on Pro and
        /// can't download X"), while under-gating silently gives paid content away to everyone. The
        /// assert means a new family added to `publish_packs.py` without a line here fails in debug
        /// and in the test suite rather than shipping either way.
        var capability: Capability {
            switch family {
            case "sectional": return .vfrCharts
            case "ifr":       return .ifrLowCharts
            case "ifrhigh":   return .ifrHighCharts
            default:
                assertionFailure("ChartCatalog.Entry: unmapped chart family in path '\(path)' — add it to `capability`")
                return .ifrHighCharts
            }
        }
    }

    static let base = "https://huggingface.co/datasets/SingularityUS/faa-charts/resolve/main"
    static let url = URL(string: "\(base)/index.json")!
}

extension ChartCatalog.Entry {
    private enum CodingKeys: String, CodingKey { case id, bounds, bytes, path, sha256 }

    /// Hand-written so that a hash this build cannot read is no hash, and not a list that cannot be read: without a
    /// list the map draws no charts at all.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sha = (try? c.decodeIfPresent(String.self, forKey: .sha256)) ?? nil
        self.init(id: try c.decode(String.self, forKey: .id), bounds: try c.decode([Double].self, forKey: .bounds),
                  bytes: try c.decode(Int.self, forKey: .bytes), path: try c.decode(String.self, forKey: .path),
                  sha256: ChartPackFile.tag(sha) == nil ? nil : sha?.lowercased())
    }
}

/// What to tell the pilot when the chart in front of them is the small overview built into the app and not a
/// downloaded pack. It is drawn wherever no pack is loaded, it looks like any other chart, and it is only as
/// current as the app release it came in.
struct OverviewChart: Equatable {
    let text: String
    let isCurrent: Bool

    /// nil when the view is on a downloaded pack. `metadata` is the bundled chart's own; one that cannot be dated
    /// is reported as that, never as current.
    static func notice(metadata: [String: String], covered: Bool, asOf now: Date = Date()) -> OverviewChart? {
        guard !covered else { return nil }
        let cycle = metadata["cycle"] ?? ""
        let start = DataProvenance.date(metadata["effective"]) ?? ChartCatalog.cycleDate(cycle)
        let end = DataProvenance.date(metadata["expires"]) ?? start?.addingTimeInterval(56 * 24 * 3600)
        let name = cycle.isEmpty ? "Overview chart" : "Overview chart, cycle \(cycle)"
        guard let end else { return OverviewChart(text: name + ", date unknown", isCurrent: false) }
        if DataProvenance(source: "", cycle: cycle, effective: start, expires: end, ingestedAt: nil)
            .currency(asOf: now).isExpired { return OverviewChart(text: name + ", expired", isCurrent: false) }
        if let start, now < start.addingTimeInterval(DataProvenance.cycleBoundary) {
            return OverviewChart(text: name + ", not yet in effect", isCurrent: false)
        }
        return OverviewChart(text: name, isCurrent: true)
    }

    /// Whether the bundled chart has anything at `at`. Its declared bounds are nearly the whole world, and over open
    /// ocean there is only the satellite picture: a chart label there would vouch for a chart that is not drawn.
    static func draws(_ base: MBTilesReader, at: CLLocationCoordinate2D) -> Bool {
        guard at.latitude.isFinite, at.longitude.isFinite, abs(at.latitude) < 85, base.maxZoom >= 0, base.maxZoom <= 22 else { return false }
        let n = Double(1 << base.maxZoom), lat = at.latitude * .pi / 180
        let x = Int(((at.longitude.remainder(dividingBy: 360) + 180) / 360 * n).rounded(.down))
        let y = Int(((1 - asinh(tan(lat)) / .pi) / 2 * n).rounded(.down))
        let last = (1 << base.maxZoom) - 1
        return base.tileData(z: base.maxZoom, x: min(max(x, 0), last), y: min(max(y, 0), last)) != nil
    }

    /// Whether a downloaded pack is what draws at `point`. A pack has nothing to show when zoomed out past its
    /// shallowest level, and the overview is on screen there too.
    static func covered(_ point: MKMapPoint, tileZoom: Int, packs: [(bounds: MKMapRect, minZoom: Int)]) -> Bool {
        packs.contains { $0.bounds.contains(point) && tileZoom >= $0.minZoom }
    }
}

/// The map camera the user last settled on (M7): plain doubles + a timestamp, held transiently on
/// AppModel so a thermal teardown/rebuild of the whole `ChartMapView` restores the pilot's pan/zoom
/// instead of snapping back to the default framing. Deliberately NOT persisted — a fresh launch
/// should frame the route, and a stale (30 min+) camera is discarded.
struct SavedMapCamera: Equatable {
    let centerLat, centerLon, latDelta, lonDelta: Double
    let savedAt: Date
    /// The MapLibre zoom level, or nil when the classic map saved this. See `restorePose`.
    let zoom: Double?
    /// Which way was up: 0 with north up.
    var direction = 0.0

    init(rect: MKMapRect, now: Date) {
        let region = MKCoordinateRegion(rect)
        centerLat = region.center.latitude
        centerLon = region.center.longitude
        latDelta = region.span.latitudeDelta
        lonDelta = region.span.longitudeDelta
        savedAt = now
        zoom = nil
    }

    /// The MapLibre camera: its own center and zoom, with the visible rect kept only for its spans.
    /// On the globe the rect's midpoint is not where the map is centered.
    init(center: CLLocationCoordinate2D, zoom: Double, visible rect: MKMapRect, span shown: (lat: Double, lon: Double)? = nil,
         direction: Double = 0, now: Date) {
        let box = MKCoordinateRegion(rect).span
        centerLat = center.latitude
        centerLon = center.longitude
        latDelta = shown?.lat ?? box.latitudeDelta               // the box around a turned view is wider than the view
        lonDelta = shown?.lon ?? box.longitudeDelta
        savedAt = now
        self.zoom = zoom
        self.direction = direction.isFinite ? direction : 0
    }

    var region: MKCoordinateRegion {
        MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
                           span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta))
    }

    /// The camera's center — the fallback anchor for the internet ADS-B poll when there is no GPS fix
    /// and no typed airport, so traffic loads around what the pilot is actually looking at.
    var center: Coord { Coord(lat: centerLat, lon: centerLon) }

    /// A saved camera is restorable only within `maxAge` (30 min) of being set — a rebuild moments
    /// after a thermal blip restores; returning to a hours-old session re-frames the route instead.
    static let maxAge: TimeInterval = 30 * 60
    static func cameraIsFresh(savedAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(savedAt)
        return age >= 0 && age < maxAge
    }
}

/// Camera framing for the MapLibre map, as a center and a zoom. Never
/// `setVisibleCoordinateBounds`: on the globe that projects the box's corners, and a corner past the
/// horizon comes back as a far off-screen point, which put the camera over the South Pole.
extension SavedMapCamera {
    struct Pose: Equatable {
        let center: Coord
        let zoom: Double
        var coordinate: CLLocationCoordinate2D { .init(latitude: center.lat, longitude: center.lon) }
    }

    /// The continental US view the map opens on when it has nothing better to frame.
    static let launchPose = Pose(center: Coord(lat: 39, lon: -96), zoom: 3.2)
    /// Wider than this, a region's corners were at or past the globe's horizon: not a view to restore.
    static let maxLatDelta = 100.0, maxLonDelta = 120.0

    /// True for the untouched launch view. It is a placeholder, not somewhere the pilot chose to look.
    static func isLaunchPose(_ p: Pose) -> Bool {
        abs(p.center.lat - launchPose.center.lat) < 1 && abs(p.center.lon - launchPose.center.lon) < 1
            && abs(p.zoom - launchPose.zoom) < 0.05
    }

    var isLaunchView: Bool { zoom.map { Self.isLaunchPose(Pose(center: center, zoom: $0)) } ?? false }

    /// Where to put the MapLibre camera to restore this view, or nil when it must not be restored
    /// (unusable, or just the launch view). nil leaves the map on the continental US until a route or a
    /// fix frames it.
    func restorePose(viewSize: CGSize) -> Pose? {
        guard centerLat.isFinite, centerLon.isFinite, abs(centerLat) <= 80, abs(centerLon) <= 180 else { return nil }
        if let zoom {
            guard zoom.isFinite else { return nil }
            let pose = Pose(center: center, zoom: min(max(zoom, 0), 22))
            return Self.isLaunchPose(pose) ? nil : pose
        }
        guard latDelta.isFinite, lonDelta.isFinite, latDelta > 0, lonDelta > 0,
              latDelta <= Self.maxLatDelta, lonDelta <= Self.maxLonDelta else { return nil }
        return Self.fit(minLat: centerLat - latDelta / 2, maxLat: centerLat + latDelta / 2,
                        lonSpan: lonDelta, center: center, viewSize: viewSize, maxZoom: 22)
    }

    /// The camera that fits a route, clear of the chrome. nil for fewer than two points.
    static func routePose(_ route: [CLLocationCoordinate2D], viewSize: CGSize, onGlobe: Bool) -> Pose? {
        let lats = route.map(\.latitude), lons = route.map(\.longitude)
        guard route.count >= 2, let a = lats.min(), let b = lats.max(), let c = lons.min(), let d = lons.max(),
              a.isFinite, b.isFinite, c.isFinite, d.isFinite else { return nil }
        let y = (mercatorY(a) + mercatorY(b)) / 2
        let mid = Coord(lat: atan(sinh(y)) * 180 / .pi, lon: (c + d) / 2)
        let inner = CGSize(width: viewSize.width - 120, height: viewSize.height - 160)
        let flat = fit(minLat: a, maxLat: b, lonSpan: d - c, center: mid, viewSize: inner, maxZoom: 14)
        // Below z11 the globe draws the ground smaller than the flat map by cos(latitude), so zoom in to
        // match. The latitude nearest the equator gives the smallest correction, so the route still fits.
        guard onGlobe, flat.zoom < 11 else { return flat }
        let nearest = a <= 0 && b >= 0 ? 0 : min(abs(a), abs(b))
        let gain = -log2(max(cos(nearest * .pi / 180), 0.15))
        return Pose(center: mid, zoom: min(flat.zoom + gain, 11))
    }

    private static func mercatorY(_ lat: Double) -> Double {
        asinh(tan(min(max(lat, -85), 85) * .pi / 180))
    }

    /// Largest zoom that shows the whole box. MapLibre's world is 512 points wide at zoom 0.
    private static func fit(minLat: Double, maxLat: Double, lonSpan: Double, center: Coord,
                            viewSize: CGSize, maxZoom: Double) -> Pose {
        assert(minLat <= maxLat, "fit: inverted latitudes")
        let w = max(Double(viewSize.width), 50), h = max(Double(viewSize.height), 50)
        let xFrac = max(lonSpan / 360, 1e-7)
        let yFrac = max((mercatorY(maxLat) - mercatorY(minLat)) / (2 * .pi), 1e-7)
        let zoom = min(log2(w / 512 / xFrac), log2(h / 512 / yFrac))
        assert(zoom.isFinite, "fit: non-finite zoom")
        return Pose(center: center, zoom: min(max(zoom, 1), maxZoom))
    }
}

/// A selectable base layer. `standard`/`satellite` are Apple's base map; the FAA layers are our
/// self-hosted raster charts (packs downloaded on demand from HuggingFace, then offline).
/// A one-shot camera command from the side control bar. Token-based so tapping "+" repeatedly re-fires
/// even though the kind is unchanged; whichever engine is active consumes it by comparing the token.
enum MapCommandKind { case zoomIn, zoomOut, centerOwnship }
struct MapCommandRequest: Equatable { let token: Int; let kind: MapCommandKind }

/// The base map under the overlays. `.standard` (the plain vector road-map look) was REMOVED once the
/// globe became the only engine: on the sphere it drew the Natural Earth land polygon through the fork's
/// fill subdivision at whole-globe zoom, which is the fragmentation / z-fight path the globe base was
/// made raster to avoid — it looked broken, and `.satellite` already covers "no aeronautical chart".
/// A pilot whose saved layer was `standard` decodes to `.sectional` (the rawValue lookup nil-coalesces),
/// so the upgrade can't strand them on a blank map.
/// `.smartDark` is the decluttered night base: a bundled dark terrain-relief raster under land
/// silhouettes, with the enroute furniture (airways and off-route navaids/fixes) suppressed so only the
/// flown route, its waypoints and their published restrictions remain. AIRSPACE IS NOT SUPPRESSED — it
/// is a constraint on where the aircraft may legally be, not furniture, and it follows the pilot's own
/// toggle here as on every other base. Not an FAA chart —
/// `isRaster` is false, so it downloads nothing and shows no chart-currency pill.
enum ChartLayer: String, CaseIterable, Identifiable {
    case sectional, ifrLow, ifrHigh, satellite, smartDark
    var id: String { rawValue }

    /// Which tier this layer's downloadable packs belong to, mirroring
    /// `ChartCatalog.Entry.capability` so a per-layer button and a per-pack button cannot disagree.
    ///
    /// `nil` means "nothing to gate", not "free": `satellite` is Apple's imagery and `smartDark` is
    /// the bundled offline vector base, so neither downloads a pack from us and neither may ever be
    /// refused for a billing reason.
    var capability: Capability? {
        switch self {
        case .sectional: return .vfrCharts
        case .ifrLow:    return .ifrLowCharts
        case .ifrHigh:   return .ifrHighCharts
        case .satellite, .smartDark: return nil
        }
    }
    var short: String {
        switch self {
        case .sectional: return "VFR"; case .ifrLow: return "IFR-L"; case .ifrHigh: return "IFR-H"
        case .satellite: return "Sat"; case .smartDark: return "Dark"
        }
    }
    var title: String {
        switch self {
        case .sectional: return "VFR sectional"; case .ifrLow: return "IFR low"; case .ifrHigh: return "IFR high"
        case .satellite: return "Satellite"; case .smartDark: return "Dark (minimal)"
        }
    }
    var isRaster: Bool { self == .sectional || self == .ifrLow || self == .ifrHigh }
    func entries(_ cat: ChartCatalog?) -> [ChartCatalog.Entry] {
        switch self {
        case .sectional: return cat?.sectional ?? []
        case .ifrLow:    return cat?.ifrLow ?? []
        case .ifrHigh:   return cat?.ifrHigh ?? []
        default:         return []
        }
    }
    /// Screenshot/demo: `--chart-layer vfr|ifr|ifrh|std|sat|dark` opens the chart on that layer.
    static var launchOverride: ChartLayer? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--chart-layer"), i + 1 < a.count else { return nil }
        switch a[i + 1] {
        case "ifr": return .ifrLow; case "ifrh": return .ifrHigh; case "sat": return .satellite
        case "dark": return .smartDark
        // "std" kept as an alias so older screenshot scripts still run; the Standard base was
        // removed with the globe, so it resolves to the nearest survivor.
        case "std": return .satellite; case "vfr": return .sectional; default: return nil
        }
    }
    /// Screenshot/demo: `--chart-center lat,lon` opens the chart framed there (tests free-pan loading
    /// with no filed route).
    static var launchCenter: CLLocationCoordinate2D? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--chart-center"), i + 1 < a.count else { return nil }
        let p = a[i + 1].split(separator: ",").compactMap { Double($0) }
        guard p.count == 2 else { return nil }
        return CLLocationCoordinate2D(latitude: p[0], longitude: p[1])
    }
    /// Screenshot/demo: `--chart-span <deg>` opens the chart at that latitude span (e.g. 170 frames the
    /// whole earth to show the 3D globe on zoom-out). Overrides the default continental-US framing.
    static var launchSpan: Double? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "--chart-span"), i + 1 < a.count else { return nil }
        return Double(a[i + 1])
    }
}

/// Grow a map rect by `f`× its size on every side (used for the "keep loaded" halo around the view).
private func inflated(_ r: MKMapRect, by f: Double) -> MKMapRect {
    MKMapRect(x: r.minX - r.width * f, y: r.minY - r.height * f, width: r.width * (1 + 2 * f), height: r.height * (1 + 2 * f))
}

// MARK: - Store (catalog + route + free-pan download, bounded)

/// Per-sheet display store: opens the MapKit tile readers for the packs a route crosses (up front,
/// ungated, pinned) plus the packs under wherever the map is panned/zoomed (free-pan, gated so we
/// never mass-download when zoomed out), and evicts readers that drift far from the view and aren't on
/// the route (their SQLite connection closes) to bound memory. The catalog fetch, the on-disk pack
/// cache, and downloading live in the shared `ChartLibrary` (warmed/prefetched before the map opens),
/// so this store mostly opens already-on-disk packs with no network. All state mutated on the main actor.
@MainActor final class ChartStore: ObservableObject {
    enum Phase: Equatable { case idle, loadingCatalog, downloading, ready, empty, zoomOut, failed(String), paused }
    @Published var phase: Phase = .idle
    @Published private(set) var readers: [MBTilesReader] = []

    private let library: ChartLibrary
    private var loaded: [String: (entry: ChartCatalog.Entry, reader: MBTilesReader)] = [:]  // current layer
    private var pinned: Set<String> = []          // route-corridor packs — never evicted
    private var inFlight: Set<String> = []
    private var layer: ChartLayer = .sectional
    private var touch: [String: Int] = [:]        // last-used tick per pack — LRU eviction order
    private var touchTick = 0

    private let autoLoadSpanLimit = 7.0           // ° — beyond this (zoomed out) free-pan waits
    private let keepHalo = 1.5                     // keep packs within this many view-widths of the view
    // Keep a GENEROUS working set of packs mounted (Issue 2): a pack is only closed once we exceed
    // this many, and then the least-recently-used first — so a fast pan (and a pan back) reuses the
    // still-open packs instead of removing + re-adding overlays, which blanked the chart and made it
    // re-tile. The shared MBTilesTileOverlay tile cache means even a genuinely re-opened pack redraws
    // instantly. Memory stays bounded: readers are lightweight SQLite handles and MapKit renders only
    // visible overlays; the tile cache has its own global budget.
    private let maxLoaded = 24

    private var packs: AnyCancellable?, links: AnyCancellable?
    private static let noIndex = "Chart index unavailable"
    /// Packs whose last download did not arrive. Kept until one is mounted or asked for again.
    private var failed: Set<String> = []
    /// Bumped on a real layer change, so a load still running for the old layer stops and touches nothing.
    private var generation = 0

    init(library: ChartLibrary) {
        self.library = library
        packs = library.$packRevision.dropFirst().debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.followDisk() }
        links = library.$linkRevision.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.askAgain() }
    }

    /// A connection is back. The map may not have moved since a chart under it failed, so nothing else would ask.
    private func askAgain() {
        guard case .failed = phase, let rect = lastVisibleRect else { return }
        Task { await ensureVisible(rect, span: lastSpan, layer: layer) }
    }

    /// A pack landed, or the cycle changed: swap any mounted pack for the file that should be read now, and mount
    /// what has appeared under the view. Disk only, so it can never start a download.
    private func followDisk() {
        guard layer.isRaster, let catalog = library.catalog else { return }
        // The list has arrived since the map gave up on it: ask again for what is on screen.
        if phase == .failed(Self.noIndex) {
            phase = .empty
            if let rect = lastVisibleRect { Task { await ensureVisible(rect, span: lastSpan, layer: layer) } }
        }
        var changed = false, dropped = false
        let close = lastVisibleRect.map { isClose($0) } ?? false
        for e in layer.entries(catalog) {
            let mounted = loaded[e.id]
            // An old pack pruned at a roll keeps drawing through its open file, with nothing left to call it old.
            if let m = mounted, ChartLibrary.packCycle(m.reader.packID) != library.cycle, library.readableURL(e) == nil {
                loaded[e.id] = nil; touch[e.id] = nil; dropped = true
                continue
            }
            guard mounted != nil || (close && !inFlight.contains(e.id) && lastVisibleRect.map(e.mapRect.intersects) == true),
                  let url = library.readableURL(e), url.lastPathComponent != mounted?.reader.packID,
                  let reader = MBTilesReader(path: url.path), reader.hasTiles else { continue }
            loaded[e.id] = (e, reader); failed.remove(e.id); changed = true
        }
        guard changed || dropped else { return }
        publish()
        if inFlight.isEmpty { settle(idle: .empty) }
        if dropped, let rect = lastVisibleRect { Task { await ensureVisible(rect, span: lastSpan, layer: layer) } }
    }

    /// Sorted, because `loaded` is a Dictionary and its order changes on every mutation. The tile
    /// server's reader order decides which chart lands on top at a seam and keys its seam cache, so
    /// an unsorted publish made both flip each time a pack mounted.
    private func publish() { readers = loaded.values.map { $0.reader }.sorted { $0.packID < $1.packID } }

    /// Warm the shared catalog — usually already warm from launch, so this is a fast no-op path.
    private func ensureCatalog() async -> Bool {
        library.rollIfInForce()                    // the app may have been open when the new cycle took effect
        if library.catalog != nil { return true }
        if phase != .loadingCatalog { phase = .loadingCatalog }
        if await library.warm() { return true }
        phase = .failed(Self.noIndex)
        return false
    }

    /// Switch layer, or follow a changed route on the same one.
    ///
    /// Only a REAL layer change empties the map. A route edit used to do it too, which took the chart from under
    /// the airplane until every new pack along the route had downloaded.
    func setLayer(_ newLayer: ChartLayer, routeRects: [MKMapRect]) async {
        if newLayer != layer {
            layer = newLayer
            generation &+= 1
            loaded.removeAll(); inFlight.removeAll(); touch.removeAll(); failed.removeAll(); publish()
        }
        pinned.removeAll()
        guard newLayer.isRaster else { phase = .ready; return }
        guard await ensureCatalog(), layer == newLayer, let catalog = library.catalog else { return }
        let route = newLayer.entries(catalog).filter { e in routeRects.contains { e.mapRect.intersects($0) } }
        pinned = Set(route.map(\.id))
        // Everything the device already has, before waiting on any download.
        mountFromDisk(route.filter { loaded[$0.id] == nil && !inFlight.contains($0.id) })
        // What is ON SCREEN comes before the rest of the route. The map asks for the visible packs the instant
        // the layer flips, but that request usually lands before this Task has set `layer`, so ensureVisible
        // refused it as the wrong layer — and nothing asked again until the pilot panned. A chart switch with
        // no route left the whole screen on the bundled low-res base indefinitely.
        if let rect = lastVisibleRect { await load(rects: [rect], gated: true) }
        guard layer == newLayer else { return }
        if !routeRects.isEmpty {
            await load(rects: routeRects, gated: false)          // the whole corridor, pinned above
        } else if lastVisibleRect == nil, loaded.isEmpty, inFlight.isEmpty {
            phase = .empty
        }
    }

    /// The last region the map reported, whatever layer it was asked for under (see setLayer).
    private var lastVisibleRect: MKMapRect?
    /// How wide that view is, in degrees, when the rect does not say: the box around a turned view is wider than the view.
    private var lastSpan: Double?

    /// Free-pan: ensure the packs under the visible region are loaded (gated by zoom/scope so panning
    /// around at a wide zoom doesn't mass-download), and evict packs that have drifted away.
    func ensureVisible(_ rect: MKMapRect, span: Double? = nil, layer visibleLayer: ChartLayer) async {
        lastVisibleRect = rect; lastSpan = span
        guard visibleLayer == layer, layer.isRaster, await ensureCatalog(), visibleLayer == layer else { return }
        await load(rects: [rect], gated: true)
    }

    /// Zoomed in far enough that free-pan may load packs.
    private func isClose(_ rect: MKMapRect) -> Bool {
        if let lastSpan, let last = lastVisibleRect, MKMapRectEqualToRect(rect, last) { return lastSpan <= autoLoadSpanLimit }
        let span = MKCoordinateRegion(rect).span
        return span.latitudeDelta <= autoLoadSpanLimit && span.longitudeDelta <= autoLoadSpanLimit
    }

    /// Open every one of `entries` that is on the device. No download. Returns whether any was mounted.
    ///
    /// `readableURL`, not only this cycle's file: on a cycle roll the pilot's downloaded packs are still on
    /// disk under the PREVIOUS cycle's filename, and asking only for the current one blanked the
    /// chart the moment a new index.json was adopted. Falls back to the newest copy on disk and
    /// the Downloads screen offers the re-download (ChartLibrary.stalePackCount).
    @discardableResult
    private func mountFromDisk(_ entries: [ChartCatalog.Entry]) -> Bool {
        var any = false
        for e in entries where loaded[e.id] == nil {
            guard let url = library.readableURL(e), let reader = MBTilesReader(path: url.path) else { continue }
            loaded[e.id] = (e, reader); failed.remove(e.id); any = true
        }
        if any { publish() }
        return any
    }

    private func load(rects: [MKMapRect], gated: Bool) async {
        guard let catalog = library.catalog, let primary = rects.first else { return }
        let gen = generation
        var idle: Phase = gated ? .zoomOut : .empty
        if gated, !isClose(primary) {
            evict(near: rects)
            settle(idle: idle)
            return
        }
        var todo = layer.entries(catalog).filter { e in
            loaded[e.id] == nil && !inFlight.contains(e.id) && (!library.wasStopped(e.id) || library.readableURL(e) != nil)
                && rects.contains { e.mapRect.intersects($0) }
        }
        // Load in batches of 6 so a single pan never mass-downloads; if truncated we self-drive the rest.
        let truncated = gated && todo.count > 6
        if truncated {
            // Packs on disk first: six that cannot be had must not hide the ones that can.
            let have = library.idsOnDisk()
            todo = Array((todo.filter { have.contains($0.id) } + todo.filter { !have.contains($0.id) }).prefix(6))
        }
        // Did this pass actually consume any work? The self-drive at the bottom re-enters with a `todo`
        // rebuilt from `loaded[e.id] == nil && !inFlight.contains(e.id)`, and a FAILED download leaves
        // the entry in neither set — so the next pass's list is byte-identical and the recursion never
        // terminates. Offline that is immediate (URLSession does not wait for connectivity here), and
        // it is the ordinary airborne case: a gated free-pan under the span limit with more than six
        // uncached packs in view, which an IFR-low or sectional view over the eastern US routinely has.
        // The pill then spins "Loading charts…" for the rest of the flight instead of ever reaching the
        // honest ".failed(tap to retry)" branch, nothing can cancel it (the caller is a detached
        // fire-and-forget Task), and each async pass keeps its parent frame alive.
        var anyLoaded = mountFromDisk(todo)
        let missing = todo.filter { loaded[$0.id] == nil }
        if !missing.isEmpty {
            if await download(missing, routeOnly: !gated, generation: gen) { anyLoaded = true }
            guard gen == generation else { return }               // a layer switch superseded us — abort
            // Part of the route is waiting for Wi-Fi: zooming in there gets it now.
            if missing.contains(where: { loaded[$0.id] == nil && !failed.contains($0.id) }) { idle = .zoomOut }
        }
        evict(near: rects)
        // A stationary map fires no more regionDidChange, so drive the next batch ourselves until the
        // region is fully served (dedup shrinks todo by 6 each pass → terminates).
        // Self-drive ONLY on progress, so every pass strictly shrinks a finite `todo` and this terminates.
        // A pass that loaded nothing falls through to the phase branch below and reports the failure the
        // pilot can act on, instead of grinding on invisibly.
        if truncated, anyLoaded {
            await load(rects: rects, gated: gated)
            return
        }
        settle(idle: idle, asked: gated ? [] : rects)
    }

    private func isInView(_ e: ChartCatalog.Entry) -> Bool {
        lastVisibleRect.map { isClose($0) && e.mapRect.intersects($0) } ?? false
    }

    /// Fetch `entries` one after another, mounting each as it lands. Returns whether any did.
    ///
    /// A chart missing UNDER THE VIEW is fetched on any connection, cellular included, whatever "Wi-Fi only" says.
    /// The owner's decision: being without the chart is worse than the data it costs. The rest of the route was not
    /// asked for by looking at it, so it obeys the setting.
    private func download(_ entries: [ChartCatalog.Entry], routeOnly: Bool, generation gen: Int) async -> Bool {
        phase = .downloading
        var any = false
        for e in entries {                                        // bounded by the catalog
            if loaded[e.id] != nil { any = true; continue }
            // Marked one at a time, so a pack waiting its turn here can still be taken first by the view that needs it.
            guard !inFlight.contains(e.id) else { continue }
            // The route has changed since this run started and no longer needs this one.
            if routeOnly, !pinned.contains(e.id) { continue }
            if routeOnly, !isInView(e) {
                let may = await library.mayPrefetch()
                guard gen == generation else { return any }
                guard may, loaded[e.id] == nil, !inFlight.contains(e.id) else { continue }
            }
            inFlight.insert(e.id); failed.remove(e.id)
            let url = await library.ensureOnDisk(e)
            // A layer switch cleared `inFlight`, and the new layer's own marks may be in it by now.
            guard gen == generation else { return any }
            inFlight.remove(e.id)
            if loaded[e.id] != nil { any = true; continue }       // `followDisk` mounted it first
            if let url, let reader = MBTilesReader(path: url.path) {
                loaded[e.id] = (e, reader)
                publish()
                any = true                // set ONLY for a pack that is mounted: a looser test reinstates the loop
            } else if !library.network.isPaused(.charts), !library.wasStopped(e.id) {
                failed.insert(e.id)       // paused or stopped by the pilot is not a failure
            }
        }
        return any
    }

    /// Say how things stand, once nothing is on its way.
    ///
    /// Judged by the packs UNDER THE VIEW. Packs from elsewhere stay mounted long after the pilot has flown out
    /// of them, and counting those as "ready" hid a failed download of the chart being looked at. Equally, a
    /// failed pack far down the route must not put a failure over a good chart. `asked` is what to judge by when
    /// the view cannot say: the map has not reported yet, or it is zoomed out with nothing mounted.
    private func settle(idle: Phase, asked: [MKMapRect] = []) {
        guard inFlight.isEmpty, layer.isRaster else { return }
        let view = lastVisibleRect.flatMap { isClose($0) ? $0 : nil }
        let judged = view.map { [$0] } ?? (loaded.isEmpty ? asked : [])
        let missing = layer.entries(library.catalog).filter { e in
            loaded[e.id] == nil && !library.wasStopped(e.id) && judged.contains { e.mapRect.intersects($0) }
        }
        // A pack that did not arrive because the pilot switched chart packs OFF is not a failure,
        // and must not be reported as one: "Chart download failed — tap to retry" over a pause
        // the pilot set themselves sends them hunting for a network problem that is not there.
        phase = Self.settled(missing: Set(missing.map(\.id)), failed: failed,
                             paused: library.network.isPaused(.charts), anyLoaded: !loaded.isEmpty, idle: idle,
                             why: library.usingFAA ? "Not built yet — see Downloads"
                                : library.noRoom ? "No space left for this chart" : "Chart download failed")
    }

    nonisolated static func settled(missing: Set<String>, failed: Set<String>, paused: Bool, anyLoaded: Bool,
                                    idle: Phase, why: String) -> Phase {
        if !missing.isEmpty, paused { return .paused }
        if !missing.isDisjoint(with: failed) { return .failed(why) }
        return anyLoaded ? .ready : idle
    }

    /// Bound memory WITHOUT churning the working set (Issue 2). First mark every in-view pack as
    /// freshly used; then, only if we're over `maxLoaded`, close the least-recently-used packs that
    /// are neither pinned (on the route) nor within the keep-halo of the current view. Under the cap
    /// nothing is closed and no `publish()` fires — so panning around never removes + re-adds
    /// overlays (which blanked the chart and forced a re-tile).
    private func evict(near rects: [MKMapRect]) {
        for (id, pair) in loaded where rects.contains(where: { pair.entry.mapRect.intersects($0) }) {
            touchTick += 1; touch[id] = touchTick
        }
        guard loaded.count > maxLoaded else { return }
        let halos = rects.map { inflated($0, by: keepHalo) }
        let evictable = loaded.filter { pair in
            !pinned.contains(pair.key) && !halos.contains(where: { pair.value.entry.mapRect.intersects($0) })
        }.map(\.key)
        guard !evictable.isEmpty else { return }
        let overflow = loaded.count - maxLoaded
        assert(overflow > 0, "evict only trims when over the cap")
        let toClose = evictable.sorted { (touch[$0] ?? 0) < (touch[$1] ?? 0) }.prefix(overflow)   // LRU first
        for id in toClose { loaded[id] = nil; touch[id] = nil }   // readers deinit → sqlite3_close
        publish()
    }
}

// MARK: - MKMapView chart view

/// The unified flight-plan map: the selected base layer (one or more seamless FAA raster packs, or
/// Apple's map) with the filed route (magenta line + waypoints), airspace outlines (Class B/C/D + special
/// use) and nearby navaids/airports (bundled nav DB), your aircraft's live position (device GPS + Stratux), and
/// ADS-B traffic. As you pan/zoom, `onVisibleRegion` asks the store to load the charts under the new
/// area (free-pan) and the context layers refresh to what's in view. Uses `MKMapView` (SwiftUI's `Map`
/// can't host tile overlays).
struct ChartMapView: UIViewRepresentable {
    let layer: ChartLayer
    let readers: [MBTilesReader]
    let route: [ResolvedLeg]
    var procedure: [ResolvedLeg] = []                // a previewed coded procedure (approach/SID/STAR), georeferenced
    var breadcrumb: [Coord] = []                     // flight-recorder trail (translucent orange)
    var radarTemplate: String? = nil                 // live precipitation-radar tile URL (nil = layer off)
    let showAirspace: Bool
    let showNearby: Bool
    var showAirways: Bool = true     // enroute V/J/T/Q routes as tappable lines (zoom-gated)
    let initialCenter: Coord?        // frame here when there's no filed route (device / Stratux position)
    var ownship: Coord? = nil        // your aircraft's position (Stratux GPS, else device GPS) — one marker
    var ownshipCourse: Double? = nil // true course when moving, to rotate the ownship symbol
    /// 1-sigma horizontal accuracy of the device fix, in metres — drawn as the accuracy ring. nil for a
    /// Stratux fix (that receiver reports satellites/fix type, not a metre radius) or with no fix.
    var ownshipAccuracyM: Double? = nil
    /// Integrity of the fix behind the symbol — tints ownship and its ring.
    var ownshipIntegrity: GPSIntegrityState = .unknown
    /// "2 min": the position is the last known one, this old. Drawn as a grey outline.
    var ownshipOldAge: String? = nil
    let onVisibleRegion: (MKMapRect) -> Void
    let onTapObjects: ([IdentifiedObject]) -> Void   // tap / long-press → ranked objects there (empty = nothing)
    let focus: Coord?                                // recenter here when it changes (search result)
    var restoreCamera: SavedMapCamera? = nil         // M7: re-frame to the user's last pan/zoom after a thermal rebuild
    var plateOverlay: PlateOverlayState? = nil       // a georeferenced approach plate superimposed on the map
    var onPlateAnchors: ((CGPoint, CGPoint)?) -> Void = { _ in }   // plate top-corner screen-points → host chrome
    var searchHighlight: CLLocationCoordinate2D? = nil            // a pulsing search-result marker (layer-independent)
    var onSearchPoint: (CGPoint?) -> Void = { _ in }             // its screen-point → the SwiftUI pulsing overlay
    @ObservedObject var model: AppModel

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let mv = MKMapView()
        mv.delegate = context.coordinator
        mv.pointOfInterestFilter = .excludingAll
        mv.showsCompass = true
        // NOT showsUserLocation: MapKit's built-in user location runs its OWN high-accuracy CLLocationManager
        // (a second GPS session on top of our DeviceLocation) and keeps the map's location subsystem hot
        // (accuracy halo, heading) — a real battery/heat cost while the map just sits there. We draw a single
        // static ownship marker from our one GPS feed (Stratux, else DeviceLocation) instead, updated only
        // when the position actually changes.
        mv.showsUserLocation = false
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.delegate = context.coordinator           // coexist with MapKit's own pan/zoom recognizers
        mv.addGestureRecognizer(tap)
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        hold.delegate = context.coordinator
        mv.addGestureRecognizer(hold)
        // The measuring rulers. Their recognizers go on the MAP VIEW, not on a SwiftUI overlay, because
        // the whole problem is arbitrating with MapKit's own pinch, rotate and two-finger tap — which
        // can only be done from inside the same recognizer graph. See `MapRulerController`.
        context.coordinator.attachRuler(to: mv)
        context.coordinator.requestLocation()
        let realistic = model.terrain3DEnabled && !model.thermalSerious
        Self.configure(mv, for: layer, realistic: realistic)
        context.coordinator.appliedLayer = layer
        context.coordinator.appliedRealistic = realistic
        // Theme the Apple base + the coordinator palette from first paint (day = light base, Dark = dark).
        mv.overrideUserInterfaceStyle = Self.interfaceStyle(layer: layer, theme: model.theme)
        context.coordinator.mapTheme = MapTheme.forLayer(layer, theme: model.theme)
        context.coordinator.appliedTheme = model.theme
        let center = ChartLayer.launchCenter ?? CLLocationCoordinate2D(latitude: 39, longitude: -96)
        let s = ChartLayer.launchSpan ?? 42
        mv.setRegion(MKCoordinateRegion(center: center,
                                        span: MKCoordinateSpan(latitudeDelta: s, longitudeDelta: s * 1.3)), animated: false)
        return mv
    }

    /// Base-map configuration per layer. Using a `MKMapConfiguration` with an *elevation style* (rather
    /// than the flat 2D `mapType`) gives the Apple base layers realistic 3D terrain; the FAA raster
    /// layers keep a muted flat base under their tiles.
    ///
    /// `realistic` requests 3D terrain on the Apple base layers. It's OPT-IN (persisted `terrain3DEnabled`,
    /// default OFF) and force-disabled under thermal pressure — continuous 3D Metal terrain rendering is
    /// the biggest map-alone heat source and ran on every launch when it was default-on, so the map now
    /// opens flat (cool) and the pilot enables terrain from the layers menu if they want it.
    static func configure(_ mv: MKMapView, for layer: ChartLayer, realistic: Bool) {
        let elevation: MKMapConfiguration.ElevationStyle = realistic ? .realistic : .flat
        switch layer {
        case .satellite:
            mv.preferredConfiguration = MKHybridMapConfiguration(elevationStyle: elevation)
        case .sectional, .ifrLow, .ifrHigh, .smartDark:
            // `.smartDark` on the FALLBACK engine is a best-effort dark Apple base only: the muted
            // standard config with POIs stripped. The declutter (suppressed airways/airspace/off-route
            // navaids) and the terrain-relief base live in the MapLibre engine, which is the shipping
            // one — this path exists so a pilot dropped onto the fallback still gets a dark, quiet map
            // rather than a broken one.
            let c = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
            c.pointOfInterestFilter = .excludingAll
            mv.preferredConfiguration = c
        }
    }

    /// The Apple base's light/dark appearance. `.smartDark` forces dark whatever the app theme, because
    /// the mode IS a night base — a light Apple base under it would defeat the point.
    static func interfaceStyle(layer: ChartLayer, theme: AppTheme) -> UIUserInterfaceStyle {
        if layer == .smartDark { return .dark }
        return theme == .day ? .light : .dark
    }

    /// Apply a side-bar camera command on the classic MKMapView: halve/double the region span (zoom), or
    /// re-frame around the ownship at a ~12 NM span. Span is clamped so a runaway can't zoom past sanity.
    static func applyMapCommand(_ kind: MapCommandKind, _ mv: MKMapView, ownship: CLLocationCoordinate2D?) {
        switch kind {
        case .zoomIn:  zoomRegion(mv, factor: 0.5)
        case .zoomOut: zoomRegion(mv, factor: 2.0)
        case .centerOwnship:
            guard let o = ownship else { return }
            mv.setRegion(MKCoordinateRegion(center: o, span: MKCoordinateSpan(latitudeDelta: 0.2, longitudeDelta: 0.2)),
                         animated: true)
        }
    }
    private static func zoomRegion(_ mv: MKMapView, factor: Double) {
        var r = mv.region
        let lat = max(min(r.span.latitudeDelta * factor, 120), 0.0025)
        let lon = max(min(r.span.longitudeDelta * factor, 120), 0.0025)
        r.span = MKCoordinateSpan(latitudeDelta: lat, longitudeDelta: lon)
        mv.setRegion(r, animated: true)
    }

    func updateUIView(_ mv: MKMapView, context: Context) {
        let c = context.coordinator
        c.onVisibleRegion = onVisibleRegion
        c.onTapObjects = onTapObjects
        c.onPlateAnchors = onPlateAnchors
        c.onSearchPoint = onSearchPoint
        c.searchHighlightCoord = searchHighlight
        c.emitSearchPoint(mv)                             // keep the pulsing search marker glued to its spot
        c.emitRulerSegments()                             // ... and the measuring rulers
        c.routeLegs = route                               // hit-test source for filed waypoints
        c.routeIdents = Set(route.map { $0.ident })
        let realistic = model.terrain3DEnabled && !model.thermalSerious
        // Entering or leaving `.smartDark` swaps the whole palette, not just the base config — so note it
        // before reconfiguring and force the restyle below (the theme itself may not have changed).
        let paletteLayerChanged = (c.appliedLayer == .smartDark) != (layer == .smartDark)
        if c.appliedLayer != layer || c.appliedRealistic != realistic {
            c.appliedLayer = layer; c.appliedRealistic = realistic
            Self.configure(mv, for: layer, realistic: realistic)
        }
        // One-shot fallback-engine restyle on an explicit theme change (before the route/procedure
        // reconciles below, so they rebuild in this same pass with the new palette).
        if c.appliedTheme != model.theme || paletteLayerChanged {
            c.appliedTheme = model.theme
            c.noteThemeChanged(mv, theme: model.theme)
        }

        // Reconcile the route line + waypoint markers whenever the filed route changes (initial resolve,
        // or a tap-to-edit add/insert/remove) — remove the old, draw the new.
        let routeKey = route.map { "\($0.ident)|\($0.coord.lat),\($0.coord.lon)" }
        if routeKey != c.lastRouteKey {
            c.lastRouteKey = routeKey
            if let ro = c.routeOverlay { mv.removeOverlay(ro); c.routeOverlay = nil }
            mv.removeAnnotations(c.waypointAnnotations); c.waypointAnnotations = []
            if route.count >= 2 {
                let coords = route.map { $0.coord.clCoordinate }
                let line = MKPolyline(coordinates: coords, count: coords.count)
                mv.addOverlay(line, level: .aboveLabels)
                c.routeOverlay = line
            }
            if !route.isEmpty {
                let wps = route.map { WaypointAnnotation($0) }
                mv.addAnnotations(wps); c.waypointAnnotations = wps
            }
        }

        // Reconcile the previewed coded procedure (approach/SID/STAR) — a cyan georeferenced line through
        // its fixes with labeled markers — whenever the selected procedure changes.
        let procKey = procedure.map { "\($0.ident)|\($0.coord.lat),\($0.coord.lon)" }
        if procKey != c.lastProcKey {
            c.lastProcKey = procKey
            if let po = c.procedureOverlay { mv.removeOverlay(po); c.procedureOverlay = nil }
            mv.removeAnnotations(c.procedureFixes); c.procedureFixes = []
            if procedure.count >= 2 {
                let coords = procedure.map { $0.coord.clCoordinate }
                let line = MKPolyline(coordinates: coords, count: coords.count)
                mv.addOverlay(line, level: .aboveLabels)
                c.procedureOverlay = line
            }
            if !procedure.isEmpty {
                let fixes = procedure.map { ProcedureFixAnnotation($0) }
                mv.addAnnotations(fixes); c.procedureFixes = fixes
                // Frame the procedure when it first appears — and claim `didFrame` so the initial
                // route-framing pass below (which runs once the async route resolves) doesn't snap the
                // view back to the whole route and clobber this.
                if procedure.count >= 2 {
                    var r = MKCoordinateRegion(MKPolyline(coordinates: procedure.map { $0.coord.clCoordinate }, count: procedure.count).boundingMapRect)
                    r.span.latitudeDelta = min(max(r.span.latitudeDelta * 1.4, 0.15), 3)
                    r.span.longitudeDelta = min(max(r.span.longitudeDelta * 1.4, 0.15), 3)
                    mv.setRegion(r, animated: true)
                    c.didFrame = true
                }
            }
        }

        // Live flight-recorder breadcrumb (where the aircraft HAS BEEN). The point count is the change
        // signature: append-only during a recording + reset-to-empty on stop, so a changed count is the ONLY
        // way the trail differs. BATTERY: a remove+re-add invalidates MapKit's overlay tiles and re-tessellates
        // the WHOLE (growing) polyline, so batch it — rebuild every 5 appends (~10 s of trail lag, invisible at
        // chart zoom) instead of every recorder tick; a reset (count drops) or the first drawable pair applies
        // immediately.
        let trackRebuild = breadcrumb.count < c.lastTrackCount                       // stopped/cleared
            || (c.lastTrackCount < 2 && breadcrumb.count >= 2)                       // first drawable points
            || breadcrumb.count < 16                                                 // early trail: draw every point
            || breadcrumb.count - c.lastTrackCount >= 5                              // batched appends (long trail)
        if trackRebuild {
            c.lastTrackCount = breadcrumb.count
            if let to = c.trackOverlay { mv.removeOverlay(to); c.trackOverlay = nil }
            if breadcrumb.count >= 2 {
                let coords = breadcrumb.map { $0.clCoordinate }
                let line = TrackPolyline(coordinates: coords, count: coords.count)
                if let ro = c.routeOverlay { mv.insertOverlay(line, below: ro) }   // magenta route stays on top
                else { mv.addOverlay(line, level: .aboveLabels) }
                c.trackOverlay = line
            }
        }

        // The filed route's stretches out of glide of every runway (`RouteGlideExposure`): striped, under
        // the route line like the breadcrumb. Keyed on the geometry, so a plan that sits unchanged for the
        // whole flight is drawn once — MapKit re-tessellates an overlay on every remove/re-add.
        let gaps = model.showRouteGlideGaps ? model.routeGlideGapLines : []
        let gapKey = gaps.map { $0.map { "\($0.lat),\($0.lon)" }.joined(separator: "|") }.joined(separator: "/")
        if gapKey != c.lastGlideGapKey {
            c.lastGlideGapKey = gapKey
            mv.removeOverlays(c.glideGapOverlays); c.glideGapOverlays = []
            for line in gaps where line.count >= 2 {                              // bounded by the gaps
                let coords = line.map { $0.clCoordinate }
                let band = GlideGapPolyline(coordinates: coords, count: coords.count)
                if let ro = c.routeOverlay { mv.insertOverlay(band, below: ro) }   // route stays on top
                else { mv.addOverlay(band, level: .aboveLabels) }
                c.glideGapOverlays.append(band)
            }
            assert(c.glideGapOverlays.count <= gaps.count, "glide gaps: drew more bands than gaps")
        }

        // Incrementally reconcile the raster overlays to `readers` (they come and go as you pan). Tiles
        // sit at the bottom of the label level so airspace outlines + the route line draw over the chart.
        // With the live map background OFF the FAA raster replaces the Apple base outright (see
        // MBTilesTileOverlay.init); flipping that toggle — or the WebP compatibility toggle, which is
        // baked in at overlay init — remounts the overlays with the new mode.
        let replacesBase = !model.mapBackgroundEnabled
        let nativeWebP = MBTilesTileOverlay.webpNativePassthrough
        if c.appliedReplacesBase != replacesBase || c.appliedNativeWebP != nativeWebP {
            c.appliedReplacesBase = replacesBase
            c.appliedNativeWebP = nativeWebP
            for (_, ov) in c.overlays { mv.removeOverlay(ov) }
            c.overlays.removeAll()
        }
        let want = Set(readers.map(ObjectIdentifier.init))
        for (rid, ov) in c.overlays where !want.contains(rid) { mv.removeOverlay(ov); c.overlays[rid] = nil }
        for r in readers {
            let rid = ObjectIdentifier(r)
            guard c.overlays[rid] == nil else { continue }
            let ov = MBTilesTileOverlay(reader: r, replacesBase: replacesBase)
            mv.insertOverlay(ov, at: 0, level: .aboveLabels)
            c.overlays[rid] = ov
        }

        // NASA GIBS satellite smoke overlay: translucent, drawn just above the chart tiles and below
        // the vector overlays (route/airspace/hazards stay crisp on top). Reconciled here so a pack
        // added/removed on a pan (always inserted at index 0) keeps the chart below the smoke. Gated on
        // the thermal state like the other network map layers so a hot device stops pulling tiles.
        c.syncSmoke(mv, on: model.showSmoke && !model.thermalSerious)
        c.syncRadar(mv, template: radarTemplate)   // live precipitation radar (nil template = off)

        // Reconcile the superimposed plate. Rebuild the MKOverlay only when the PLACEMENT changes
        // (opacity-only changes still need a rebuild since the renderer reads it, but the geoKey
        // guards against churn on unrelated re-renders). Drawn above the chart tiles + route.
        reconcilePlate(mv, c)

        if !c.didFrame {
            // M7: after a thermal teardown rebuilt this view, restore the user's last pan/zoom FIRST
            // (a fresh launch has no saved camera → falls through to route/launch framing; a stale
            // one is discarded so an hours-later return re-frames the route).
            if let cam = restoreCamera, !cam.isLaunchView,
               SavedMapCamera.cameraIsFresh(savedAt: cam.savedAt, now: Date()) {
                mv.setRegion(cam.region, animated: false)
                c.didFrame = true
            } else if route.count >= 2 {
                let coords = route.map { $0.coord.clCoordinate }
                var region = MKCoordinateRegion(MKPolyline(coordinates: coords, count: coords.count).boundingMapRect)
                region.span.latitudeDelta = min(region.span.latitudeDelta * 1.3 + 0.1, 4.5)
                region.span.longitudeDelta = min(region.span.longitudeDelta * 1.3 + 0.1, 5.0)
                mv.setRegion(region, animated: false)
                c.didFrame = true
            } else if let center = ChartLayer.launchCenter ?? initialCenter?.clCoordinate {
                mv.setRegion(MKCoordinateRegion(center: center, span: MKCoordinateSpan(latitudeDelta: 1.4, longitudeDelta: 1.4)), animated: false)
                c.didFrame = true
            }
        }

        // Context layers refresh when a toggle changes (region changes refresh via the delegate); the
        // first pass forces one so airspace/nearby/airways appear without waiting for a pan.
        if c.showAirspace != showAirspace || c.showNearby != showNearby || c.showAirways != showAirways || !c.didContext {
            c.showAirspace = showAirspace; c.showNearby = showNearby; c.showAirways = showAirways; c.didContext = true
            c.refreshContext(mv)
        }

        if let f = focus, f != c.lastFocus {          // center on a search result
            c.lastFocus = f
            mv.setRegion(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: f.lat, longitude: f.lon),
                                            span: MKCoordinateSpan(latitudeDelta: 0.5, longitudeDelta: 0.5)), animated: true)
        }

        // Manual side-bar camera command (zoom / center-on-ownship). Token-guarded so each tap fires once.
        if let cmd = model.mapCommand, cmd.token != c.lastMapCommandToken {
            c.lastMapCommandToken = cmd.token
            let own = ownship.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            Self.applyMapCommand(cmd.kind, mv, ownship: own)
        }

        // One-shot frame request (a plate sent to the map frames the WHOLE plate so its corner controls
        // are on-screen). Consumed immediately — cleared outside the view update to avoid re-publishing.
        if let r = model.mapFrameRect {
            // Top padding clears the console header (the map extends full-screen beneath it) so the
            // plate's top corners — where its ✕/opacity controls ride — land visibly below the bars.
            mv.setVisibleMapRect(r, edgePadding: UIEdgeInsets(top: 250, left: 40, bottom: 80, right: 40),
                                 animated: true)
            c.didFrame = true                          // claims the initial-framing slot, like a procedure preview
            let m = model
            Task { @MainActor in m.mapFrameRect = nil }
        }

        c.syncDynamic(mv, aircraft: model.aircraft, tags: model.trafficAltitudeTags, ownship: ownship, ownshipCourse: ownshipCourse,
                      accuracyM: ownshipAccuracyM, integrity: ownshipIntegrity,
                      isOld: ownshipOldAge != nil)
        c.syncHazards(mv, events: model.showHazards ? model.hazardEvents : [])
        c.syncTFRs(mv, tfrs: model.showTFRs ? model.tfrs : [])
        // The storm layer needs no toggle of its own: `convectiveDrawCells` is already empty unless the
        // pilot switched a storm-alert source on and it found something, and a third control deciding
        // whether the hazard you asked to be warned about is visible would be a control nobody can
        // reason about. The alert's own toggles are in the same Map-layers panel.
        c.syncConvectiveCells(mv, cells: model.convectiveDrawCells,
                              threatIDs: Set(model.convectiveThreats.map(\.cell.id)),
                              at: model.convectiveDrawAt)
    }

    /// Reconcile the superimposed plate overlay. ANY change (placement or opacity) rebuilds the overlay:
    /// a fresh renderer is the only way to get a fresh draw — MapKit caches drawn overlay content, and
    /// neither `setNeedsDisplay()` nor compositor `alpha` reliably updates it on device (alpha is baked
    /// into the draw; see `PlateOverlayRenderer`). The new overlay is ADDED BEFORE the old is removed so
    /// the plate never blanks for a frame mid-slide.
    ///
    /// The plate's corner CONTROLS are SwiftUI views hosted by MapHostView; this reconcile just keeps
    /// the coordinator's corner coordinates current and streams their screen-points up (`emitPlateAnchors`
    /// — also called continuously from the region-change delegate so the controls ride the plate).
    private func reconcilePlate(_ mv: MKMapView, _ c: Coordinator) {
        guard let s = plateOverlay else {
            if let old = c.plateOverlayObj { mv.removeOverlay(old); c.plateOverlayObj = nil; c.plateKey = nil }
            if c.plateCorners != nil { c.plateCorners = nil; c.onPlateAnchors(nil) }
            if c.plateMapRect != nil {
                c.plateMapRect = nil
                c.refreshContext(mv)                 // plate cleared → restore the labels it was masking
            }
            return
        }

        // Overlay image — rebuild on placement, opacity, OR invert change.
        if c.plateKey != s.geoKey || c.plateOverlayObj?.opacity != s.opacity
            || c.plateOverlayObj?.inverted != s.inverted {
            let old = c.plateOverlayObj
            let n = PlateImageOverlay(state: s)
            mv.addOverlay(n, level: .aboveLabels)   // over the chart tiles + route, under annotation labels
            c.plateOverlayObj = n
            if let old { mv.removeOverlay(old) }    // after the add — overlap, never a gap
            // SAFETY: annotation views (airspace altitude boxes, nearby markers, airway capsules) render
            // ABOVE every overlay in MapKit — over the plate too, masking it even at full opacity. Track
            // the plate's footprint and re-run the context refresh, which suppresses labels inside it.
            let newRect = n.boundingMapRect
            if !(c.plateMapRect.map { MKMapRectEqualToRect($0, newRect) } ?? false) {
                c.plateMapRect = newRect
                c.refreshContext(mv)
            }
        }
        if c.plateKey != s.geoKey || c.plateCorners == nil {
            c.plateCorners = (
                PlatePlacement.corner(centerLat: s.centerLat, centerLon: s.centerLon,
                                      widthMeters: s.widthMeters, heightMeters: s.heightMeters,
                                      rotationDeg: s.rotationDeg, dxSign: -1, dySign: 1),
                PlatePlacement.corner(centerLat: s.centerLat, centerLon: s.centerLon,
                                      widthMeters: s.widthMeters, heightMeters: s.heightMeters,
                                      rotationDeg: s.rotationDeg, dxSign: 1, dySign: 1))
        }
        c.plateKey = s.geoKey
        c.emitPlateAnchors(mv)
    }

    final class Coordinator: NSObject, MKMapViewDelegate, CLLocationManagerDelegate, UIGestureRecognizerDelegate {
        var overlays: [ObjectIdentifier: MBTilesTileOverlay] = [:]
        var appliedLayer: ChartLayer?               // last base config applied — reconfigure only on a real change
        var appliedRealistic = false                // last 3D-terrain state applied to the base config (opt-in + thermal)
        var mapTheme = MapTheme.forTheme(.cockpit)  // fallback-engine palette (minimal theming pass)
        var appliedTheme: AppTheme?                 // last theme applied — restyle only on a real change
        var appliedReplacesBase = false             // last raster canReplaceMapContent mode (map-background toggle)
        var appliedNativeWebP = true                // last WebP pass-through mode (compatibility toggle)
        var plateOverlayObj: PlateImageOverlay?     // the superimposed plate, if any
        var plateKey: String?                       // geometry identity — rebuild only when placement changes
        var plateMapRect: MKMapRect?                // the plate's footprint — context labels inside it are hidden
        var plateCorners: (tl: CLLocationCoordinate2D, tr: CLLocationCoordinate2D)?  // chrome anchor coords
        var onPlateAnchors: ((CGPoint, CGPoint)?) -> Void = { _ in }   // corner screen-points → MapHostView

        /// Stream the plate's top-corner SCREEN points to the SwiftUI chrome (called on every region
        /// change tick so the ✕ / opacity controls ride the plate through pans and zooms).
        func emitPlateAnchors(_ mv: MKMapView) {
            guard let corners = plateCorners else { return }
            onPlateAnchors((mv.convert(corners.tl, toPointTo: mv),
                            mv.convert(corners.tr, toPointTo: mv)))
        }

        /// The measuring rulers' gestures and projection for THIS map view. Engine-agnostic: the same
        /// controller is attached by the MapLibre coordinator with its own two conversions.
        var ruler: MapRulerController?

        func attachRuler(to mv: MKMapView) {
            let controller = MapRulerController(
                toCoord: { [weak mv] point in
                    guard let mv else { return nil }
                    let ll = mv.convert(point, toCoordinateFrom: mv)
                    // A projection can hand back a non-finite or out-of-range coordinate for a point
                    // outside the globe; a ruler end there would poison every number derived from it.
                    guard ll.latitude.isFinite, ll.longitude.isFinite,
                          abs(ll.latitude) <= 90, abs(ll.longitude) <= 180 else { return nil }
                    return Coord(lat: ll.latitude, lon: ll.longitude)
                },
                toPoint: { [weak mv] coord in
                    guard let mv else { return .zero }
                    return mv.convert(CLLocationCoordinate2D(latitude: coord.lat, longitude: coord.lon),
                                      toPointTo: mv)
                })
            controller.attach(to: mv)
            ruler = controller
        }

        /// Re-project the rulers. Called wherever the plate anchors are — i.e. on every camera tick —
        /// so a frozen ruler stays over the ground it measured.
        func emitRulerSegments() { ruler?.refreshSegments() }

        var searchHighlightCoord: CLLocationCoordinate2D?
        var onSearchPoint: (CGPoint?) -> Void = { _ in }
        var lastMapCommandToken = 0
        /// Stream the search highlight's screen point (or nil) so the SwiftUI pulsing marker rides the map.
        func emitSearchPoint(_ mv: MKMapView) {
            guard let cc = searchHighlightCoord else { onSearchPoint(nil); return }
            onSearchPoint(mv.convert(cc, toPointTo: mv))
        }
        var routeOverlay: MKPolyline?
        var waypointAnnotations: [WaypointAnnotation] = []
        var lastRouteKey: [String] = []
        var procedureOverlay: MKPolyline?
        var procedureFixes: [ProcedureFixAnnotation] = []
        var lastProcKey: [String] = []
        var trackOverlay: TrackPolyline?             // flight-recorder breadcrumb
        var lastTrackCount = -1                       // count = the change signature (append-only + reset)
        var glideGapOverlays: [GlideGapPolyline] = [] // route stretches out of glide of every runway
        var lastGlideGapKey = ""                      // their geometry, as the change signature
        var routeIdents: Set<String> = []
        var didFrame = false
        var didContext = false
        var showAirspace = true
        var showNearby = true
        var showAirways = true
        var routeLegs: [ResolvedLeg] = []
        var lastFocus: Coord?
        var onVisibleRegion: ((MKMapRect) -> Void)?
        var onTapObjects: (([IdentifiedObject]) -> Void)?
        private var regionDebounce: DispatchWorkItem?
        private var trafficByKey: [String: TrafficAnnotation] = [:]  // keyed by Aircraft.hex (stable id) — diff, don't rebuild (L10)
        private var ownshipAnn: OwnshipAnnotation?
        private var accuracyRing: AccuracyRingOverlay?
        private var airspaceByKey: [String: MKPolygon] = [:]        // keyed so a settle diffs, never redraws all
        private var airspaceClass: [ObjectIdentifier: String] = [:]
        private var airspaceLabelByKey: [String: AirspaceLabelAnnotation] = [:]   // altitude blocks, diffed like polygons
        // NASA EONET hazard layer — diffed like airspace/traffic; the reconcile lives in
        // HazardMapLayer.swift (stored properties can't move into the extension).
        var hazardAnnByKey: [String: HazardAnnotation] = [:]
        var hazardPolyByKey: [String: MKPolygon] = [:]
        var hazardTrackByKey: [String: MKPolyline] = [:]
        var hazardOverlayCategory: [ObjectIdentifier: EONETCategory] = [:]
        var hazardEventsByID: [String: EONETEvent] = [:]
        // Live FAA TFR layer — diffed like the hazard layer; reconcile lives in TFRMapLayer.swift.
        // A NOTAM can define several affected areas (the DC SFRA has two) → one polygon + label PER AREA.
        var tfrPolyByKey: [String: [MKPolygon]] = [:]
        var tfrLabelByKey: [String: [AirspaceLabelAnnotation]] = [:]   // altitude blocks, reusing the airspace annotation
        var tfrOverlayIDs: Set<ObjectIdentifier> = []                  // marks a polygon as a TFR for the renderer
        var tfrByID: [String: TFR] = [:]                              // the full TFR for the tap probe + change detection
        // Convective storm cells — diffed like the hazard/TFR layers; reconcile + styling live in
        // ConvectiveMapLayer.swift (stored properties can't move into the extension). One shape per
        // cell (a polygon, or a polyline for a 2-point LINE TS), one optional motion arrow, one tops
        // block. `stormDigestByKey` is the change detector: see ConvectiveCellDraw.digest.
        var stormShapeByKey: [String: MKOverlay] = [:]
        var stormArrowByKey: [String: StormMotionPolyline] = [:]
        var stormLabelByKey: [String: AirspaceLabelAnnotation] = [:]
        var stormOverlayStyle: [ObjectIdentifier: ConvectiveOverlayStyle] = [:]
        var stormDigestByKey: [String: String] = [:]
        /// The tap table for the storm layer: every cell currently drawn, and the instant its ring was
        /// advanced to. Written by `syncConvectiveCells` in the same pass that draws, so a tap cannot
        /// resolve to a cell that is not on screen or to a ring other than the one drawn.
        var stormCellByID: [String: ConvectiveCell] = [:]
        var stormDrawAt: Date = .distantPast
        var smokeOverlay: GIBSTileOverlay?                            // NASA GIBS satellite smoke layer (translucent, above the chart)
        var radarOverlay: RadarTileOverlay?                          // RainViewer precipitation radar (translucent, above the chart)
        var radarTemplate: String?                                   // last-applied radar tile URL (swap on change)
        private var nearbyByKey: [String: NearbyAnnotation] = [:]   // keyed by NavPoint.id for the same reason
        // Enroute airways — polylines + one midpoint ident label per airway, diffed like the other layers.
        var airwayByIdent: [String: AirwayPolyline] = [:]
        var airwayLabelByIdent: [String: AirwayLabelAnnotation] = [:]
        private var contextGen = 0                                  // drops stale async refreshes (rapid panning)
        private var wantFixes = false                               // hysteretic: GPS-fix layer visibility (see refreshContext)
        private var probeGen = 0                                    // drops a superseded tap probe (L12) — double-tap debounce
        private let loc = CLLocationManager()

        func requestLocation() {
            loc.delegate = self
            if loc.authorizationStatus == .notDetermined { loc.requestWhenInUseAuthorization() }
        }
        func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {}

        // Let the tap recognizer coexist with MapKit's built-in pan/zoom recognizers.
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard let mv = gr.view as? MKMapView else { return }
            beginProbe(at: gr.location(in: mv), in: mv, radius: 24, userPoint: false)
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            guard gr.state == .began, let mv = gr.view as? MKMapView else { return }
            beginProbe(at: gr.location(in: mv), in: mv, radius: 40, userPoint: true)   // press = drop a point
        }

        /// ForeFlight-style identify, split so the SLOW part runs OFF the main thread (L12). `beginProbe`
        /// does only the cheap main-actor screen math (point→coordinate, the search box), then hops the
        /// full-table `NavDatabase.nearby` scan + airspace containment off-main; `rankProbe` returns to
        /// the main actor to finish the screen-distance ranking and deliver the result. A generation
        /// counter drops a superseded probe — which also debounces a rapid double-tap to a single sheet.
        private func beginProbe(at pt: CGPoint, in mv: MKMapView, radius: Double, userPoint: Bool) {
            let ll = mv.convert(pt, toCoordinateFrom: mv)
            let here = Coord(lat: ll.latitude, lon: ll.longitude)
            // Search box: the degree-span of ~2.5× the radius around the point, floored so a zoomed-in
            // view still has a non-degenerate box.
            let (dLat, dLon) = GlobeOverlay.span(at: pt, reach: radius * 2.5) { mv.convert($0, toCoordinateFrom: mv) }
            let box = BBox(minLat: ll.latitude - dLat, minLon: ll.longitude - dLon,
                           maxLat: ll.latitude + dLat, maxLon: ll.longitude + dLon)
            probeGen &+= 1
            let gen = probeGen
            let wantAir = showAirspace   // gate airspace/SUA containment on the layer toggle, like hazards/TFRs
            Task.detached { [weak self] in
                let nearby = NavDatabase.nearby(box, types: [0, 1, 2], limit: 40)        // full-table scan — off main
                let airspaces = wantAir ? NavDatabase.airspaces(intersecting: box).filter { $0.containsCoord(here) } : []
                await MainActor.run { [weak self] in
                    guard let self, self.probeGen == gen else { return }   // a newer tap superseded this one
                    self.rankProbe(pt: pt, here: here, radius: radius, userPoint: userPoint,
                                   nearby: nearby, airspaces: airspaces, in: mv)
                }
            }
        }

        /// Finish the probe on the main actor: rank the point features (filed waypoints, the off-main
        /// navaid/airport/fix hits, live traffic) by ON-SCREEN distance, then append the containing
        /// airspaces and (for a long-press) the droppable user point first — orderings preserved verbatim.
        private func rankProbe(pt: CGPoint, here: Coord, radius: Double, userPoint: Bool,
                               nearby: [NavPoint], airspaces: [Airspace], in mv: MKMapView) {
            func screenDist(_ c: Coord) -> Double {
                let p = mv.convert(CLLocationCoordinate2D(latitude: c.lat, longitude: c.lon), toPointTo: mv)
                return Double(hypot(p.x - pt.x, p.y - pt.y))
            }
            var cands: [(object: IdentifiedObject, distance: Double)] = []
            var seen = Set<String>()

            for leg in routeLegs {                                    // filed waypoints (authoritative onRoute)
                let k = MapObjectKind(routeKind: leg.kind)
                cands.append((IdentifiedObject(kind: k, ident: leg.ident, coord: leg.coord, onRoute: true), screenDist(leg.coord)))
                seen.insert("\(k.rawValue)|\(leg.ident)")
            }
            for np in nearby {                                        // airports/navaids/fixes near the point
                let k = MapObjectKind(routeKind: np.kind)
                let key = "\(k.rawValue)|\(np.ident)"
                if seen.contains(key) { continue }
                seen.insert(key)
                cands.append((IdentifiedObject(kind: k, ident: np.ident, coord: np.coord,
                                               onRoute: routeIdents.contains(np.ident)), screenDist(np.coord)))
            }
            for a in trafficByKey.values {                                      // live traffic (L10)
                let c = Coord(lat: a.coordinate.latitude, lon: a.coordinate.longitude)
                cands.append((IdentifiedObject(kind: .traffic, ident: a.title ?? "Traffic", coord: c, onRoute: false,
                                               traffic: a.aircraft),
                              screenDist(c)))
            }
            for h in hazardAnnByKey.values {                                    // NASA EONET hazard markers
                let c = Coord(lat: h.coordinate.latitude, lon: h.coordinate.longitude)
                cands.append((IdentifiedObject(kind: .hazard, ident: h.title ?? "Hazard", coord: c,
                                               onRoute: false, hazard: hazardEventsByID[h.eventID]),
                              screenDist(c)))
            }
            cands.append(contentsOf: airwayCandidates(pt: pt, here: here, radius: radius, in: mv))

            let ranked = MapProbe.rank(cands, within: radius)
            var hazards: [IdentifiedObject] = []
            for ev in hazardEventsByID.values where ev.polygon.count >= 3 {   // inside a hazard perimeter
                guard Geo.pointInRing(here, ev.polygon) else { continue }
                hazards.append(IdentifiedObject(kind: .hazard, ident: ev.title, coord: ev.point,
                                                onRoute: false, hazard: ev))
            }
            var liveTFRs: [IdentifiedObject] = []
            for t in tfrByID.values where t.hasGeometry {                     // inside ANY affected area
                guard t.contains(here) else { continue }
                liveTFRs.append(IdentifiedObject(kind: .tfr, ident: t.id, coord: t.labelCoord ?? here,
                                                 onRoute: false, tfr: t))
            }
            let aspObjs = airspaces.map {   // "you're inside Class B" — containment already filtered off-main
                IdentifiedObject(kind: .airspace, ident: $0.name, coord: here, onRoute: false, airspace: $0)
            }
            // The SAME ordering policy the globe uses. This engine is not decorative: a MapLibre render
            // stall drops the pilot into it mid-flight, so a restriction that opens first on the globe
            // must open first here too.
            // Storm cells, ABOVE the live TFRs in the merge — see `MapProbe.merge`. The two hit tests
            // this needs (containment for a ring, screen distance for a squall line) live with the
            // geometry in ConvectiveMapLayer.swift rather than inflating this function further.
            let storms = stormCandidates(at: pt, here: here, radius: radius, in: mv)
            var results = MapProbe.merge(ranked: ranked + hazards, storms: storms,
                                         liveTFRs: liveTFRs, airspaces: aspObjs)
            if userPoint {   // long-press: offer the exact pressed coordinate as a droppable waypoint, first
                results.insert(IdentifiedObject(kind: .userPoint, ident: UserPoint.token(here), coord: here, onRoute: false), at: 0)
            }
            onTapObjects?(results)
        }

        /// Drawn airways as tap candidates — a LINE feature: distance is point-to-nearest-segment in
        /// screen points, so tapping anywhere along the leg identifies it (points alone would only hit the
        /// fixes). The dictionary KEY is the internal "area|ident"; the card gets the polyline's DISPLAY
        /// ident ("V1") plus its area for the region-correct MEA lookup. (Extracted to keep rankProbe ≤60.)
        private func airwayCandidates(pt: CGPoint, here: Coord, radius: Double,
                                      in mv: MKMapView) -> [(object: IdentifiedObject, distance: Double)] {
            assert(radius >= 0, "airwayCandidates: negative radius")
            var out: [(object: IdentifiedObject, distance: Double)] = []
            for pl in airwayByIdent.values {
                let pts = (0..<pl.pointCount).map { mv.convert(pl.points()[$0].coordinate, toPointTo: mv) }
                var best = Double.infinity
                for i in 1..<max(pts.count, 2) where i < pts.count {              // bounded (rule 2)
                    best = min(best, Self.segmentDist(pt, pts[i - 1], pts[i]))
                }
                if best <= radius {
                    out.append((IdentifiedObject(kind: .airway, ident: pl.ident, coord: here,
                                                 onRoute: false, airwayArea: pl.area), best))
                }
            }
            return out
        }

        /// Free-pan trigger: debounce so we act once the map settles, then ask the store to load the
        /// packs under the new region and refresh the in-view context layers.
        func mapView(_ mv: MKMapView, regionDidChangeAnimated animated: Bool) {
            regionDebounce?.cancel()
            let rect = mv.visibleMapRect
            let cb = onVisibleRegion
            let work = DispatchWorkItem { [weak self, weak mv] in
                cb?(rect)
                if let self, let mv { self.refreshContext(mv) }
            }
            regionDebounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            emitPlateAnchors(mv)
            emitSearchPoint(mv)
            emitRulerSegments()
        }

        /// The chart rotation the aircraft symbols were last turned for.
        private var turnedForHeading = 0.0

        /// Fires continuously DURING a pan/zoom — keeps the plate's corner controls glued to the plate.
        func mapViewDidChangeVisibleRegion(_ mv: MKMapView) {
            emitPlateAnchors(mv)
            emitSearchPoint(mv)
            emitRulerSegments()
            turnAircraft(mv, heading: mv.camera.heading)
        }

        /// How an aircraft symbol is turned. The artwork points east, and an annotation view stays square to
        /// the screen, so the chart's own rotation comes off the track. Below zero is no course: the dot.
        static func symbolTransform(track: Double, heading: Double) -> CGAffineTransform {
            guard track >= 0, heading.isFinite else { return .identity }
            return CGAffineTransform(rotationAngle: CGFloat((track - 90 - heading) * .pi / 180))
        }

        /// Turn the aircraft on screen with the chart. Only when it has rotated: this runs every frame of a pan.
        func turnAircraft(_ mv: MKMapView, heading: Double) {
            guard abs(heading - turnedForHeading) > 0.1 else { return }
            turnedForHeading = heading
            for a in trafficByKey.values {                         // bounded: 128 aircraft at most
                (mv.view(for: a) as? TrafficMarkerView)?.turn(Self.symbolTransform(track: a.track, heading: heading))
            }
            if let o = ownshipAnn {
                mv.view(for: o)?.transform = Self.symbolTransform(track: o.course, heading: heading)
            }
        }

        /// Recompute the in-view context layers (airspace outlines [Class B/C/D + special use] + nearby navaids/airports)
        /// off-main for the settled region. Gated on angular scale so a zoomed-out view stays legible, and
        /// count-capped to keep MapKit snappy. Mirrors `RouteMapSheet`'s former overlay refresh.
        /// One-shot fallback-engine restyle on an explicit theme change: flip the Apple base's
        /// appearance, swap the palette, and rebuild the colored vector overlays through their own
        /// reconcile paths (which preserve z-levels). TFR/hazard overlays recolor on their next
        /// natural reconcile — their identity-keyed caches refresh with the live feeds.
        func noteThemeChanged(_ mv: MKMapView, theme: AppTheme) {
            assert(Thread.isMainThread, "overlay mutation must run on the main thread")
            // The selected base can override the theme (`.smartDark` is a fixed night palette), so resolve
            // through forLayer — appliedLayer is set by the layer-change block that runs just before this.
            let lyr = appliedLayer ?? .sectional
            mapTheme = MapTheme.forLayer(lyr, theme: theme)
            mv.overrideUserInterfaceStyle = ChartMapView.interfaceStyle(layer: lyr, theme: theme)
            for (key, poly) in airspaceByKey {                       // bounded: on-screen ring cap is 260
                mv.removeOverlay(poly); airspaceClass[ObjectIdentifier(poly)] = nil; airspaceByKey[key] = nil
            }
            for (key, pl) in airwayByIdent { mv.removeOverlay(pl); airwayByIdent[key] = nil }
            lastRouteKey = []; lastProcKey = []                       // rebuilt by the same update pass
            if let to = trackOverlay { mv.removeOverlay(to); trackOverlay = nil }
            lastTrackCount = -1
            mv.removeOverlays(glideGapOverlays); glideGapOverlays = []; lastGlideGapKey = ""
            refreshContext(mv)                                        // repopulate airspace/airways recolored
        }

        func refreshContext(_ mv: MKMapView) {
            let region = mv.region
            let scale = max(region.span.latitudeDelta,
                            region.span.longitudeDelta * cos(region.center.latitude * .pi / 180))
            let wantAir = showAirspace && scale < 14
            let wantNear = showNearby && scale < 5.5
            let wantAwy = showAirways && scale < 9        // airways clutter a continent-level view
            // Fixes are dense — show them only zoomed in close, with a hysteresis dead band (show < 2.2,
            // hide > 2.7) so a view hovering near the threshold doesn't flip the whole fix layer on/off.
            if scale < 2.2 { wantFixes = true } else if scale > 2.7 { wantFixes = false }
            let showFixes = wantNear && wantFixes
            let bb = BBox(region: region, margin: 0.15)
            let idents = routeIdents
            contextGen &+= 1
            let gen = contextGen
            Task { [weak self, weak mv] in
                let out = await Task.detached(priority: .userInitiated) {
                    () -> (rings: [(key: String, coords: [CLLocationCoordinate2D], cls: String)],
                           labels: [(key: String, coord: CLLocationCoordinate2D, ceil: String, floor: String, cls: String)],
                           near: [NavPoint], airways: [AirwaySegment]) in
                    var rings: [(key: String, coords: [CLLocationCoordinate2D], cls: String)] = []
                    var labels: [(key: String, coord: CLLocationCoordinate2D, ceil: String, floor: String, cls: String)] = []
                    if wantAir {
                        // Draw the most safety-critical first so the 260-ring cap never drops a P/R area.
                        let order: [String: Int] = ["TFR": 0, "P": 1, "R": 2, "B": 3, "C": 4, "W": 5, "MOA": 6, "A": 7, "D": 8]
                        let asp = NavDatabase.airspaces(intersecting: bb)
                            .sorted { (order[$0.cls] ?? 9, $0.name) < (order[$1.cls] ?? 9, $1.name) }
                        building: for a in asp {
                            for (j, ring) in a.rings.enumerated() {
                                rings.append((key: "\(a.id)-\(j)",
                                              coords: ring.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) },
                                              cls: a.cls))
                                if rings.count >= 260 { break building }
                            }
                        }
                        // Altitude blocks only once zoomed in enough to be legible; placed on each area's
                        // top edge (its northernmost vertex).
                        if scale < 7 {
                            for a in asp where labels.count < 140 {
                                guard let top = a.rings.flatMap({ $0 }).max(by: { $0.lat < $1.lat }) else { continue }
                                labels.append((key: "\(a.id)",
                                               coord: CLLocationCoordinate2D(latitude: top.lat, longitude: top.lon),
                                               ceil: AirspaceLabelAnnotation.altText(a.ceilingLimit.ft, agl: a.ceilingLimit.agl),
                                               floor: AirspaceLabelAnnotation.altText(a.floorLimit.ft, agl: a.floorLimit.agl), cls: a.cls))
                            }
                        }
                    }
                    // Airports + navaids always fill the `wantNear` band. Fixes (dense RNAV/GPS waypoints)
                    // are scanned SEPARATELY with their own budget when zoomed in close, so a flood of
                    // fixes can never crowd airports/navaids out of a shared nearest-N cap (they'd lose their
                    // icons). Gives GPS fixes a blue-triangle icon without cluttering a regional view.
                    var near: [NavPoint] = wantNear
                        ? NavDatabase.nearby(bb, types: [0, 1], limit: 160).filter { !idents.contains($0.ident) }
                        : []
                    if showFixes {
                        // Enroute RNAV fixes + CIFP terminal/approach fixes (SID/STAR/approach waypoints),
                        // deduped by ident so an approach fix that's also an enroute fix isn't plotted twice.
                        var seen = Set(near.map(\.ident))
                        seen.formUnion(idents)
                        for np in NavDatabase.nearby(bb, types: [2], limit: 90) where seen.insert(np.ident).inserted {
                            near.append(np)
                        }
                        for np in CIFP.terminalFixes(inRegion: bb, limit: 120) where seen.insert(np.ident).inserted {
                            // A procedure fix that's really a navaid (a VOR used as an IAF) must not draw as
                            // a fix triangle — skip it (the navaid layer owns its hexagon). Off-main + NavMeta
                            // is warmed, so this is a cheap dict check.
                            if NavMeta.navaid(np.ident) == nil { near.append(np) }
                        }
                    }
                    let airways: [AirwaySegment] = wantAwy ? Airways.inRegion(bb) : []
                    return (rings, labels, near, airways)
                }.value
                guard let self, let mv, gen == self.contextGen else { return }   // a newer refresh superseded us
                self.applyAirspace(out.rings, to: mv)
                // SAFETY: annotation views always render ABOVE map overlays — including an overlaid
                // approach plate, which they would mask even at full opacity. Suppress context labels
                // whose anchor falls inside the plate's footprint (the apply diffs remove existing ones).
                self.applyAirspaceLabels(out.labels.filter { !self.maskedByPlate($0.coord) }, to: mv)
                self.applyNearby(out.near.filter {
                    !self.maskedByPlate(CLLocationCoordinate2D(latitude: $0.coord.lat, longitude: $0.coord.lon))
                }, to: mv)
                self.applyAirways(out.airways, to: mv)
            }
        }

        /// True when a context label anchored at `c` would sit on top of the overlaid plate.
        func maskedByPlate(_ c: CLLocationCoordinate2D) -> Bool {
            guard let r = plateMapRect else { return false }
            return r.contains(MKMapPoint(c))
        }

        /// Diff the airway polylines + their midpoint ident labels against what's drawn (same
        /// keep/remove/add pattern as airspace, so panning never redraws in-view airways). The POLYLINE
        /// renders below the plate (overlay order), but the label is an annotation — masked like the rest.
        private func applyAirways(_ segs: [AirwaySegment], to mv: MKMapView) {
            // Keyed by area|ident (seg.key) — same-ident airways in different ARINC areas are distinct.
            let wanted = Set(segs.map(\.key))
            for (key, pl) in airwayByIdent where !wanted.contains(key) {
                mv.removeOverlay(pl); airwayByIdent[key] = nil
            }
            for seg in segs where airwayByIdent[seg.key] == nil {
                guard seg.points.count >= 2 else { continue }   // producer guarantees this; defend the index below
                var coords = seg.points.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
                let pl = AirwayPolyline(coordinates: &coords, count: coords.count)
                pl.ident = seg.ident
                pl.area = seg.area
                // ABOVE the raster tile block (inserted at 0…overlays.count) but below airspace/route, so
                // airways aren't hidden under an opaque FAA chart. Index 0 (the old value) is the BOTTOM of
                // the level — under the rasters.
                mv.insertOverlay(pl, at: overlays.count, level: .aboveLabels)
                airwayByIdent[seg.key] = pl
            }
            // Labels reconciled separately so a plate appearing/disappearing re-evaluates the masking
            // without touching the polylines.
            var wantedLabels: [String: (String, CLLocationCoordinate2D)] = [:]
            for seg in segs where seg.points.count >= 2 {
                let mid = seg.points[seg.points.count / 2]
                let c = CLLocationCoordinate2D(latitude: mid.lat, longitude: mid.lon)
                if !maskedByPlate(c) { wantedLabels[seg.key] = (seg.ident, c) }
            }
            for (key, ann) in airwayLabelByIdent where wantedLabels[key] == nil {
                mv.removeAnnotation(ann); airwayLabelByIdent[key] = nil
            }
            for (key, val) in wantedLabels where airwayLabelByIdent[key] == nil {
                let ann = AirwayLabelAnnotation(ident: val.0, coord: val.1)
                mv.addAnnotation(ann)
                airwayLabelByIdent[key] = ann
            }
        }

        /// Diff the airspace polygons against what's already drawn — keep in-view ones untouched (no
        /// flicker on pan), remove those that left, add those that entered. Inserted below the route line
        /// so the magenta route stays on top; class is tracked in a side map for the renderer.
        private func applyAirspace(_ rings: [(key: String, coords: [CLLocationCoordinate2D], cls: String)], to mv: MKMapView) {
            let wanted = Set(rings.map(\.key))
            for (key, poly) in airspaceByKey where !wanted.contains(key) {
                mv.removeOverlay(poly); airspaceClass[ObjectIdentifier(poly)] = nil; airspaceByKey[key] = nil
            }
            for r in rings where airspaceByKey[r.key] == nil {
                let p = MKPolygon(coordinates: r.coords, count: r.coords.count)
                airspaceClass[ObjectIdentifier(p)] = r.cls
                airspaceByKey[r.key] = p
                if let ro = routeOverlay { mv.insertOverlay(p, below: ro) } else { mv.addOverlay(p, level: .aboveLabels) }
            }
        }

        /// Diff the airspace altitude blocks like the polygons — keep in-view ones, add/remove the rest.
        private func applyAirspaceLabels(
            _ labels: [(key: String, coord: CLLocationCoordinate2D, ceil: String, floor: String, cls: String)],
            to mv: MKMapView) {
            let wanted = Set(labels.map(\.key))
            let gone = airspaceLabelByKey.filter { !wanted.contains($0.key) }
            if !gone.isEmpty { mv.removeAnnotations(Array(gone.values)); gone.keys.forEach { airspaceLabelByKey[$0] = nil } }
            var added: [AirspaceLabelAnnotation] = []
            for l in labels where airspaceLabelByKey[l.key] == nil {
                let a = AirspaceLabelAnnotation(coord: l.coord, ceiling: l.ceil, floor: l.floor,
                                                color: Self.airspaceColor(l.cls))
                airspaceLabelByKey[l.key] = a; added.append(a)
            }
            if !added.isEmpty { mv.addAnnotations(added) }
        }

        /// Same incremental diff for nearby navaids/airports — annotations that stay in view are never
        /// removed/re-added, so they don't blink as you scroll.
        private func applyNearby(_ near: [NavPoint], to mv: MKMapView) {
            let wanted = Set(near.map(\.id))
            let gone = nearbyByKey.filter { !wanted.contains($0.key) }
            if !gone.isEmpty { mv.removeAnnotations(Array(gone.values)); gone.keys.forEach { nearbyByKey[$0] = nil } }
            var added: [NearbyAnnotation] = []
            for np in near where nearbyByKey[np.id] == nil {
                let a = NearbyAnnotation(np); nearbyByKey[np.id] = a; added.append(a)
            }
            if !added.isEmpty { mv.addAnnotations(added) }
        }

        // Airspace colours by class/type. Class B/D blue, C magenta (sectional style); Special Use gets
        // aeronautical hazard colours — Prohibited/Restricted/Warning red family, MOA purple, Alert amber.
        static func airspaceColor(_ cls: String) -> UIColor {
            switch cls {
            case "C":   return UIColor(red: 0.76, green: 0.09, blue: 0.36, alpha: 1)   // Class C magenta
            case "TFR": return UIColor(red: 0.97, green: 0.08, blue: 0.20, alpha: 1)   // TFR vivid red
            case "R":   return UIColor(red: 0.86, green: 0.13, blue: 0.13, alpha: 1)   // Restricted red
            case "P":   return UIColor(red: 0.63, green: 0.00, blue: 0.00, alpha: 1)   // Prohibited dark red
            case "W":   return UIColor(red: 0.91, green: 0.34, blue: 0.11, alpha: 1)   // Warning red-orange
            case "A":   return UIColor(red: 0.80, green: 0.60, blue: 0.00, alpha: 1)   // Alert amber
            case "MOA": return UIColor(red: 0.56, green: 0.22, blue: 0.78, alpha: 1)   // MOA purple
            default:    return UIColor(red: 0.18, green: 0.44, blue: 0.93, alpha: 1)   // Class B/D blue
            }
        }
        /// Special-use types get a heavier, filled treatment so they read as restrictions, not class rings.
        static func isSpecialUse(_ cls: String) -> Bool { ["TFR", "R", "P", "W", "A", "MOA"].contains(cls) }

        /// Add/remove the NASA GIBS satellite smoke overlay. Inserted just above the chart tiles (index
        /// = current chart-tile count) so it draws over the chart yet under the vector overlays. The
        /// overlay computes its imagery date live per request, fetches its own remote tiles, and fails
        /// soft offline; `on` is already gated on the thermal state at the call site.
        func syncSmoke(_ mv: MKMapView, on: Bool) {
            assert(Thread.isMainThread, "overlay mutation must run on the main thread")
            if on {
                guard smokeOverlay == nil else { return }
                let o = GIBSTileOverlay(layer: .smoke)
                mv.insertOverlay(o, at: overlays.count, level: .aboveLabels)
                smokeOverlay = o
                assert(smokeOverlay != nil, "smoke overlay retained after insert")
            } else if let o = smokeOverlay {
                mv.removeOverlay(o)
                smokeOverlay = nil
            }
        }

        /// Reconcile the RainViewer precipitation-radar overlay. Unlike smoke (a static GIBS date), the radar
        /// tile URL rolls over every ~10 min, so swap the overlay whenever the template CHANGES (or clears).
        func syncRadar(_ mv: MKMapView, template: String?) {
            assert(Thread.isMainThread, "overlay mutation must run on the main thread")
            guard template != radarTemplate else { return }
            radarTemplate = template
            if let o = radarOverlay { mv.removeOverlay(o); radarOverlay = nil }
            guard let template else { return }
            let o = RadarTileOverlay(urlTemplate: template)   // z-clamp + overzoom configured in its init
            mv.insertOverlay(o, at: overlays.count, level: .aboveLabels)
            radarOverlay = o
        }

        func mapView(_ mv: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            // The accuracy ring: how far off the plotted position could be, at 1 sigma. Faint fill so it
            // reads as uncertainty rather than as an airspace boundary.
            if let ring = overlay as? AccuracyRingOverlay {
                let color = Self.integrityTint(ring.integrity)
                let r = MKCircleRenderer(circle: ring)
                r.strokeColor = color.withAlphaComponent(0.55)
                r.lineWidth = 1
                r.fillColor = color.withAlphaComponent(0.10)
                return r
            }
            if let plate = overlay as? PlateImageOverlay { return PlateOverlayRenderer(plate) }
            // GIBS satellite smoke — a translucent tile overlay; matched before the opaque chart tiles.
            if let smoke = overlay as? GIBSTileOverlay {
                let r = MKTileOverlayRenderer(tileOverlay: smoke)
                r.alpha = smoke.layer.alpha
                return r
            }
            if let radar = overlay as? RadarTileOverlay {   // precipitation radar — translucent, over the chart
                let r = MKTileOverlayRenderer(tileOverlay: radar)
                r.alpha = 0.6
                return r
            }
            if let tile = overlay as? MKTileOverlay { return MKTileOverlayRenderer(tileOverlay: tile) }
            // EONET hazards first — identity-keyed so a hazard polygon is never mistaken for airspace.
            if let cat = hazardOverlayCategory[ObjectIdentifier(overlay)] {
                let color = HazardAnnotation.tint(cat, night: mapTheme.id == .night)
                if let poly = overlay as? MKPolygon {
                    let r = MKPolygonRenderer(polygon: poly)
                    r.strokeColor = color
                    r.lineWidth = 1.5
                    r.fillColor = color.withAlphaComponent(0.12)
                    return r
                }
                if let line = overlay as? MKPolyline {                // storm track — dashed
                    let r = MKPolylineRenderer(polyline: line)
                    r.strokeColor = color
                    r.lineWidth = 2
                    r.lineDashPattern = [6, 4]
                    return r
                }
            }
            // Live TFRs next — identity-keyed like hazards so a TFR polygon is never mistaken for airspace.
            if tfrOverlayIDs.contains(ObjectIdentifier(overlay)), let poly = overlay as? MKPolygon {
                let color = mapTheme.airspaceColor("TFR")
                let r = MKPolygonRenderer(polygon: poly)
                r.strokeColor = color
                r.lineWidth = 2.4                                  // bold restriction outline
                r.fillColor = color.withAlphaComponent(0.18)
                return r
            }
            // Convective cells — identity-keyed like the two above, and asked BEFORE the generic
            // polygon/polyline branches, which would otherwise paint a storm as Class D airspace.
            if let r = stormRenderer(for: overlay) { return r }
            if let poly = overlay as? MKPolygon {
                let cls = airspaceClass[ObjectIdentifier(poly)] ?? "D"
                let color = mapTheme.airspaceColor(cls)
                let r = MKPolygonRenderer(polygon: poly)
                r.strokeColor = color
                if Self.isSpecialUse(cls) {                        // restrictions: bolder outline + more fill
                    r.lineWidth = (cls == "R" || cls == "P" || cls == "TFR") ? 2.4 : 1.8
                    if cls == "MOA" || cls == "A" { r.lineDashPattern = [7, 4] }   // advisory areas dashed
                    r.fillColor = color.withAlphaComponent((cls == "P" || cls == "TFR") ? 0.18 : 0.10)
                } else {
                    r.lineWidth = cls == "D" ? 1.2 : 1.5
                    if cls == "D" { r.lineDashPattern = [4, 3] }
                    r.fillColor = color.withAlphaComponent(0.05)
                }
                return r
            }
            if let awy = overlay as? AirwayPolyline {             // enroute airway — chart-style, per theme
                let r = MKPolylineRenderer(polyline: awy)
                r.strokeColor = mapTheme.airway
                r.lineWidth = 1.6
                return r
            }
            if let track = overlay as? TrackPolyline {            // flight-recorder breadcrumb
                let r = MKPolylineRenderer(polyline: track)
                r.strokeColor = mapTheme.track
                r.lineWidth = 4
                return r
            }
            if let band = overlay as? GlideGapPolyline {          // route out of glide — wide stripes
                let r = MKPolylineRenderer(polyline: band)
                r.strokeColor = mapTheme.glideGap
                r.lineWidth = 12
                r.lineDashPattern = [12, 10]
                r.lineCap = .butt
                return r
            }
            if let line = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: line)
                if line === procedureOverlay {                    // previewed procedure — dashed
                    r.strokeColor = mapTheme.procedure
                    r.lineWidth = 3
                    r.lineDashPattern = [8, 5]
                } else {                                          // filed route — solid
                    r.strokeColor = mapTheme.route
                    r.lineWidth = 3
                }
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mv: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            switch annotation {
            case let w as WaypointAnnotation:
                let v = mv.dequeueReusableAnnotationView(withIdentifier: "wp") as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "wp")
                v.annotation = annotation; v.markerTintColor = w.tint; v.glyphText = w.glyph
                v.displayPriority = .required; v.titleVisibility = .adaptive; v.animatesWhenAdded = false
                return v
            case is ProcedureFixAnnotation:
                let v = mv.dequeueReusableAnnotationView(withIdentifier: "proc") as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "proc")
                v.annotation = annotation
                v.markerTintColor = UIColor(red: 0.16, green: 0.78, blue: 0.94, alpha: 1)
                v.glyphText = "◇"; v.displayPriority = .required; v.titleVisibility = .adaptive; v.animatesWhenAdded = false
                return v
            case let n as NearbyAnnotation:
                let v = mv.dequeueReusableAnnotationView(withIdentifier: "near") as? NearbyMarkerView
                    ?? NearbyMarkerView(annotation: annotation, reuseIdentifier: "near")
                v.annotation = annotation
                v.configure(ident: n.ident, glyph: n.glyph)
                return v
            case let awy as AirwayLabelAnnotation:
                let v = mv.dequeueReusableAnnotationView(withIdentifier: "awylbl") as? AirwayLabelView
                    ?? AirwayLabelView(annotation: annotation, reuseIdentifier: "awylbl")
                v.annotation = annotation
                v.configure(ident: awy.ident)
                return v
            case let a as AirspaceLabelAnnotation:
                let v = mv.dequeueReusableAnnotationView(withIdentifier: "asplbl") as? AirspaceLabelView
                    ?? AirspaceLabelView(annotation: annotation, reuseIdentifier: "asplbl")
                v.annotation = annotation
                v.configure(a)
                return v
            case let t as TrafficAnnotation:
                let v = mv.dequeueReusableAnnotationView(withIdentifier: "tfc") as? TrafficMarkerView
                    ?? TrafficMarkerView(annotation: annotation, reuseIdentifier: "tfc")
                v.annotation = annotation
                v.turn(Self.symbolTransform(track: t.track, heading: mv.camera.heading))
                v.show(tag: t.tag)
                return v
            case let h as HazardAnnotation:
                let v = mv.dequeueReusableAnnotationView(withIdentifier: "haz") as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: "haz")
                v.annotation = annotation
                v.markerTintColor = HazardAnnotation.tint(h.category)
                v.glyphImage = UIImage(systemName: h.category.glyph)
                v.displayPriority = .defaultHigh; v.titleVisibility = .adaptive; v.animatesWhenAdded = false
                return v
            case let o as OwnshipAnnotation:
                let v = mv.dequeueReusableAnnotationView(withIdentifier: "own") ?? MKAnnotationView(annotation: annotation, reuseIdentifier: "own")
                o.iconStyle = .current
                v.annotation = annotation
                v.image = Self.ownPlane(for: o.integrity, style: o.iconStyle, directional: o.course >= 0, isOld: o.isOld)
                v.transform = Self.symbolTransform(track: o.course, heading: mv.camera.heading)
                return v
            default: return nil
            }
        }

        /// Reconcile traffic/ownship IN PLACE, keyed on each aircraft's stable hex id (L10): survivors
        /// get a KVO `coordinate` write (MapKit animates the marker gliding to its new position) and a
        /// refreshed title/heading, departed aircraft are removed, and new ones added. The old code
        /// removed + re-added EVERY annotation whenever any aircraft moved, so the whole field blinked
        /// each ADS-B tick. Incoming is bounded (rule 2) and de-duped by hex.
        func syncDynamic(_ mv: MKMapView, aircraft: [Aircraft], tags: [String: String] = [:], ownship: Coord?, ownshipCourse: Double? = nil,
                         accuracyM: Double? = nil, integrity: GPSIntegrityState = .unknown,
                         isOld: Bool = false) {
            var incoming: [String: Aircraft] = [:]
            var order: [String] = []
            for ac in aircraft.prefix(128) {                       // bound the field (rule 2)
                guard ac.coordinate != nil, !ac.hex.isEmpty, incoming[ac.hex] == nil else { continue }
                incoming[ac.hex] = ac; order.append(ac.hex)
            }
            let plan = TrafficReconcile.plan(existing: Set(trafficByKey.keys), incoming: order)
            for hex in plan.remove {                               // departed
                if let a = trafficByKey.removeValue(forKey: hex) { mv.removeAnnotation(a) }
            }
            for hex in plan.update {                               // survivors — move + refresh in place
                guard let a = trafficByKey[hex], let ac = incoming[hex], let c = ac.coordinate else { continue }
                let nc = c.clCoordinate                            // @objc dynamic → animated glide + a MapKit re-layout
                if a.coordinate.latitude != nc.latitude || a.coordinate.longitude != nc.longitude { a.coordinate = nc }
                if a.title != ac.label { a.title = ac.label }
                a.aircraft = ac
                let newTag = tags[hex] ?? ""
                if a.tag != newTag {
                    a.tag = newTag
                    (mv.view(for: a) as? TrafficMarkerView)?.show(tag: newTag)
                }
                let newTrack = ac.trackDeg ?? 0
                if a.track != newTrack {
                    a.track = newTrack
                    // On-screen view: rotate now. Off-screen: viewFor applies a fresh transform on reuse.
                    (mv.view(for: a) as? TrafficMarkerView)?
                        .turn(Self.symbolTransform(track: newTrack, heading: mv.camera.heading))
                }
            }
            for hex in plan.add {                                  // new arrivals
                guard let ac = incoming[hex], let c = ac.coordinate else { continue }
                let a = TrafficAnnotation(); a.coordinate = c.clCoordinate; a.title = ac.label; a.track = ac.trackDeg ?? 0
                a.aircraft = ac; a.tag = tags[hex] ?? ""
                trafficByKey[hex] = a; mv.addAnnotation(a)
            }
            if let ownship {                                       // ownship: move in place, or add once
                let a: OwnshipAnnotation
                if let existing = ownshipAnn {
                    a = existing
                    let nc = ownship.clCoordinate                  // only write when moved — an unconditional
                    if a.coordinate.latitude != nc.latitude || a.coordinate.longitude != nc.longitude {   // @objc
                        a.coordinate = nc                          // dynamic write fires KVO → MapKit re-layout
                    }
                } else { a = OwnshipAnnotation(); a.coordinate = ownship.clCoordinate; ownshipAnn = a; mv.addAnnotation(a) }
                let course = ownshipCourse ?? a.course             // no course now → hold the last one
                let gainedCourse = a.course < 0 && course >= 0     // dot → pointed symbol
                if a.course != course {                            // rotate only when the course actually changes
                    a.course = course
                    if let v = mv.view(for: a) {
                        v.transform = Self.symbolTransform(track: course, heading: mv.camera.heading)
                    }
                }
                let style = OwnshipIconStyle.current               // re-draw only on an actual change of
                if a.integrity != integrity || a.iconStyle != style || a.isOld != isOld || gainedCourse {   // tint or shape
                    a.integrity = integrity; a.iconStyle = style; a.isOld = isOld
                    if let v = mv.view(for: a) {
                        v.image = Self.ownPlane(for: integrity, style: style, directional: course >= 0, isOld: isOld)
                    }
                }
            } else if let a = ownshipAnn { mv.removeAnnotation(a); ownshipAnn = nil }
            syncAccuracyRing(mv, center: ownship, accuracyM: accuracyM, state: integrity)
        }

        /// Keep the 1-sigma accuracy ring in step with ownship. `MKCircle` is immutable, so a change means
        /// remove + add — gated on a MATERIAL change (>10 m of drift, >15% of radius, or a new integrity
        /// state) so a 1 Hz fix stream doesn't thrash the renderer with a fresh overlay every second.
        private func syncAccuracyRing(_ mv: MKMapView, center: Coord?, accuracyM: Double?,
                                      state: GPSIntegrityState) {
            guard let center, let accuracyM, accuracyM > 0 else {
                if let old = accuracyRing { mv.removeOverlay(old); accuracyRing = nil }
                return
            }
            assert(accuracyM.isFinite, "accuracy radius must be finite")
            if let old = accuracyRing {
                let moved = Geo.nmBetween(Coord(lat: old.coordinate.latitude, lon: old.coordinate.longitude),
                                          center) * 1852.0
                let grew = abs(old.radius - accuracyM) / max(old.radius, 1)
                if moved <= 10, grew <= 0.15, old.integrity == state { return }
                mv.removeOverlay(old)
            }
            let ring = AccuracyRingOverlay(center: center.clCoordinate, radius: accuracyM)
            ring.integrity = state
            accuracyRing = ring
            mv.addOverlay(ring, level: .aboveRoads)                // under the symbols, over the chart
        }

        /// OTHER AIRCRAFT. A chevron, not a disc, and smaller than ownship.
        ///
        /// ⚠️ IT MUST POINT EAST AT ZERO ROTATION. Both engines pre-bake `rot = track - 90`, so a
        /// target tracking 090° is drawn unrotated — the same convention the `airplane` SF Symbol
        /// this replaces happened to satisfy by pointing right. A chevron drawn pointing up would put
        /// every target on the display 90° out, which on a traffic display is wrong DATA, not a
        /// cosmetic slip.
        ///
        /// Why a chevron at all: a filled disc is a position and nothing more, and at 26pt it covered
        /// a meaningful piece of chart — over a busy terminal area the discs merged into a single
        /// orange mass (reported from the air). An arrowhead is smaller, occludes less, and carries
        /// the one fact a disc threw away: which way the thing is going.
        ///
        /// The dark outline is not decoration. Orange on a white sectional is low contrast at this
        /// size, and traffic is the one overlay that must stay readable over every base.
        private static func chevron(fill: UIColor, d: CGFloat) -> UIImage {
            assert(d > 4, "chevron: too small to draw")
            return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
                let p = UIBezierPath()
                p.move(to: CGPoint(x: d * 0.94, y: d * 0.50))     // tip, pointing east
                p.addLine(to: CGPoint(x: d * 0.14, y: d * 0.12))  // upper trailing corner
                p.addLine(to: CGPoint(x: d * 0.42, y: d * 0.50))  // the notch that makes it a chevron
                p.addLine(to: CGPoint(x: d * 0.14, y: d * 0.88))  // lower trailing corner
                p.close()
                p.lineWidth = 1.3
                p.lineJoinStyle = .round
                fill.setFill(); p.fill()
                UIColor.black.withAlphaComponent(0.85).setStroke(); p.stroke()
            }
        }

        static let traffic: UIImage = chevron(fill: .systemOrange, d: 18)
        /// Rendered once per (style, tint) — the maps ask on every integrity change and every reuse.
        /// Main-thread only, like every other MapKit/MapLibre image request here.
        private static var ownPlaneCache: [String: UIImage] = [:]

        /// Ownship symbol in the pilot's chosen shape (`OwnshipIconStyle`), tinted by integrity.
        /// Every state is drawn: a poor fix is orange or red, never missing. A last known position is a grey
        /// outline, whatever its state was, so it cannot pass for a current one. `directional: false` (no course known yet) draws
        /// a plain dot: every shape points somewhere, and an unrotated one would claim a 090 heading.
        static func ownPlane(for state: GPSIntegrityState,
                             style: OwnshipIconStyle = .current, directional: Bool = true,
                             isOld: Bool = false) -> UIImage {
            let key = "\(directional ? style.rawValue : "dot")-\(isOld ? "old" : String(state.rawValue))"
            let tint = isOld ? UIColor.darkGray : integrityTint(state)
            if let hit = ownPlaneCache[key] { return hit }
            let img = directional ? style.image(fill: tint, d: 32, hollow: isOld)
                                  : OwnshipIconStyle.dotImage(fill: tint, d: 32, hollow: isOld)
            ownPlaneCache[key] = img
            return img
        }

        /// Colour ladder shared by the symbol and its accuracy ring.
        static func integrityTint(_ state: GPSIntegrityState) -> UIColor {
            switch state {
            case .degraded:             return .systemOrange
            case .unreliable, .suspect: return .systemRed
            case .unknown, .nominal:    return .systemBlue
            }
        }
    }
}

// MARK: - Annotations

final class WaypointAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let tint: UIColor
    let glyph: String
    init(_ leg: ResolvedLeg) {
        coordinate = leg.coord.clCoordinate
        if UserPoint.isUserPoint(leg.ident) {           // a dropped user waypoint — short coord label, own glyph
            title = UserPoint.label(leg.ident)
            tint = UIColor(red: 0.98, green: 0.65, blue: 0.14, alpha: 1)   // amber
            glyph = "◆"
            return
        }
        title = leg.ident
        switch leg.kind {
        case .airport:  tint = UIColor(red: 0.91, green: 0.47, blue: 0.98, alpha: 1); glyph = "A"
        case .vor:      tint = UIColor(red: 0.20, green: 0.83, blue: 0.60, alpha: 1); glyph = "V"
        case .waypoint: tint = UIColor(red: 0.38, green: 0.65, blue: 0.98, alpha: 1); glyph = "F"
        default:        tint = .lightGray; glyph = "•"
        }
    }
}

/// A fix on a previewed coded procedure (approach/SID/STAR) — a cyan labeled marker.
final class ProcedureFixAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let title: String?
    init(_ leg: ResolvedLeg) {
        coordinate = leg.coord.clCoordinate
        title = leg.ident
    }
}

final class TrafficAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate = CLLocationCoordinate2D()
    var title: String?
    var track: Double = 0
    var aircraft: Aircraft?                  // what the card opens with
    var tag = ""                             // relative altitude, "" for none
}

/// One aircraft: the chevron, turned to its track, and its relative altitude, always upright. The view itself is
/// never turned, or the number would turn with it.
final class TrafficMarkerView: MKAnnotationView {
    private let symbol = UIImageView(image: ChartMapView.Coordinator.traffic)
    private let number = UILabel()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        // The bounds are the chevron's alone. They are what MapKit declutters against, and a number must not
        // push an airport off the chart.
        frame = CGRect(origin: .zero, size: symbol.bounds.size)
        addSubview(symbol)
        number.font = .monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        number.textColor = .black
        number.textAlignment = .center
        number.backgroundColor = UIColor.white.withAlphaComponent(0.8)
        number.layer.cornerRadius = 3
        number.layer.masksToBounds = true
        number.isHidden = true
        addSubview(number)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func turn(_ t: CGAffineTransform) { symbol.transform = t }

    /// Above the chevron for traffic above you or level with you, below it for traffic below.
    func show(tag: String) {
        number.text = tag
        number.isHidden = tag.isEmpty
        let w = ceil(number.intrinsicContentSize.width) + 5, h: CGFloat = 13
        number.frame = CGRect(x: (bounds.width - w) / 2, y: TrafficAltitude.isBelow(tag) ? bounds.height + 1 : -h - 1,
                              width: w, height: h)
    }
}

/// Pure set-diff for the live-traffic reconcile (L10) — which hex keys to add / remove / update
/// in place — extracted from the MapKit-bound coordinator so it is unit-testable. `incoming` is
/// assumed already de-duped and ordered; `remove` is sorted for deterministic output.
enum TrafficReconcile {
    struct Plan: Equatable {
        var add: [String]
        var remove: [String]
        var update: [String]
    }
    static func plan(existing: Set<String>, incoming: [String]) -> Plan {
        let incomingSet = Set(incoming)
        var add: [String] = [], update: [String] = []
        for hex in incoming {                       // preserve incoming order for add/update
            if existing.contains(hex) { update.append(hex) } else { add.append(hex) }
        }
        let remove = existing.filter { !incomingSet.contains($0) }.sorted()
        return Plan(add: add, remove: remove, update: update)
    }
}

final class OwnshipAnnotation: NSObject, MKAnnotation {
    @objc dynamic var coordinate = CLLocationCoordinate2D()
    var course: Double = -1        // true course in degrees when moving, else -1 (none yet: drawn as a dot)
    /// Integrity of the fix behind this symbol — drives its tint so a degraded position can never look
    /// like a good one.
    var integrity: GPSIntegrityState = .unknown
    var isOld = false
    /// The shape the view was last drawn in, so a Settings change re-draws a symbol already on screen.
    var iconStyle: OwnshipIconStyle = .current
}

/// The 1-sigma horizontal accuracy ring around ownship — "the true position is somewhere in here".
/// A distinct subclass so the renderer can identify it without an identity map (it is the only circle
/// overlay on the map).
final class AccuracyRingOverlay: MKCircle {
    var integrity: GPSIntegrityState = .unknown
}

/// A bundled navaid / airport plotted for map context (not on the filed route).
final class NearbyAnnotation: NSObject, MKAnnotation {
    enum Glyph { case airport, navaid, fix }
    let coordinate: CLLocationCoordinate2D
    let ident: String
    let glyph: Glyph
    init(_ np: NavPoint) {
        coordinate = CLLocationCoordinate2D(latitude: np.coord.lat, longitude: np.coord.lon)
        ident = np.ident
        switch np.kind {
        case .airport:  glyph = .airport
        case .vor:      glyph = .navaid
        default:        glyph = .fix        // 5-letter RNAV/GPS waypoint (intersection)
        }
    }
}

/// The altitude block for an airspace, placed on its top edge — ceiling over floor, in the airspace's
/// colour (chart convention). Decorative / non-selectable.
final class AirspaceLabelAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let ceiling: String
    let floor: String
    let color: UIColor
    init(coord: CLLocationCoordinate2D, ceiling: String, floor: String, color: UIColor) {
        self.coordinate = coord; self.ceiling = ceiling; self.floor = floor; self.color = color
    }
    /// Feet → the compact chart form: SFC / UNL / hundreds of feet / FLxxx, marked when above ground.
    /// An unstated altitude is two hyphens, not a dash: the map's font has no dash.
    static func altText(_ ft: Int?, agl: Bool = false) -> String {
        guard let ft else { return "--" }
        if ft >= 99_999 { return "UNL" }
        if ft <= 0 { return "SFC" }
        if agl { return "\(ft / 100) AGL" }
        if ft >= 18_000 { return "FL\(ft / 100)" }
        return "\(ft / 100)"
    }
}

/// Ceiling-over-floor altitude block on a dark pill, coloured to the airspace type.
final class AirspaceLabelView: MKAnnotationView {
    private let label = UILabel()
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 46, height: 24)
        label.frame = bounds
        label.numberOfLines = 2
        label.textAlignment = .center
        label.font = .monospacedDigitSystemFont(ofSize: 8, weight: .bold)
        label.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        label.layer.cornerRadius = 3
        label.layer.masksToBounds = true
        addSubview(label)
        displayPriority = .defaultLow      // yields to route waypoints / traffic
        collisionMode = .circle
        isEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(_ a: AirspaceLabelAnnotation) {
        let s = NSMutableAttributedString(string: "\(a.ceiling)\n\(a.floor)")
        s.addAttribute(.foregroundColor, value: a.color, range: NSRange(location: 0, length: s.length))
        label.attributedText = s
    }
}

/// Context navaid/airport/fix marker in FAA chart symbology — a blue VOR/VORTAC/VOR-DME hexagon, a magenta
/// NDB stipple circle, a standalone TACAN trefoil / DME box, a magenta airport circle, or a blue RNAV-fix
/// triangle (see `navaidGlyph`). Decorative (non-selectable), low display priority so it yields to route
/// waypoints + traffic; airports/navaids outrank fixes in collision.
final class NearbyMarkerView: MKAnnotationView {
    private let shape = UIImageView()
    private let label = UILabel()

    // Glyph size bumped 25% (12 → 15 pt) per pilot feedback for chart legibility.
    private static let glyphSize: CGFloat = 15

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        let g = Self.glyphSize
        frame = CGRect(x: 0, y: 0, width: 56, height: g + 15)
        shape.frame = CGRect(x: (56 - g) / 2, y: 0, width: g, height: g)
        addSubview(shape)
        label.frame = CGRect(x: 0, y: g + 1, width: 56, height: 12)
        label.textAlignment = .center
        label.font = .monospacedSystemFont(ofSize: 9, weight: .semibold)
        label.textColor = .white
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowOpacity = 1; label.layer.shadowRadius = 1.5; label.layer.shadowOffset = .zero
        addSubview(label)
        displayPriority = .defaultLow
        isEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(ident: String, glyph: NearbyAnnotation.Glyph) {
        label.text = ident
        switch glyph {
        case .airport: shape.image = Self.airportImg; displayPriority = MKFeatureDisplayPriority(rawValue: 260)
        case .navaid:  // pick the FAA symbol from the navaid's real type (VOR / VORTAC / VOR-DME / NDB)
            shape.image = Self.navaidGlyph(NavMeta.navaid(ident)?.type ?? "VOR")
            displayPriority = MKFeatureDisplayPriority(rawValue: 255)
        case .fix:     shape.image = Self.fixImg; displayPriority = MKFeatureDisplayPriority(rawValue: 250)  // yields to airports/navaids in collision
        }
    }

    // FAA sectional/IFR chart symbology (bold-filled with a black border so they pop on the muted base or a
    // busy sectional): VOR = blue hexagon + white centre; VORTAC = hexagon + solid corner "ears"; VOR-DME =
    // hexagon in a box; NDB = magenta stippled circle; RNAV fix = blue triangle; airport = magenta circle.
    private static let vorBlue = UIColor(red: 0.17, green: 0.36, blue: 0.75, alpha: 1)
    private static let ndbMagenta = UIColor(red: 0.78, green: 0.22, blue: 0.62, alpha: 1)

    // Accessors so the EXPERIMENTAL MapLibre migration reuses the exact FAA symbols (no duplication).
    static var airportGlyphImage: UIImage { airportImg }
    static var fixGlyphImage: UIImage { fixImg }
    static var routeFixGlyphImage: UIImage { routeFixImg }

    /// The waypoint mark for a fix ON THE FLOWN ROUTE, for the decluttered night base: a white four-point
    /// star, the enroute-chart convention for a compulsory reporting point and what a pilot expects to see
    /// marking their own path. Deliberately NOT the blue `fixImg` triangle — at that value against a
    /// near-black terrain base it reads as a smudge, and the route's own marks must be the clearest thing
    /// on the map. A thin dark rim keeps it legible where it lands on pale relief.
    private static let routeFixImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let c = CGPoint(x: d / 2, y: d / 2)
            let outer = d / 2 - 1.5, inner = outer * 0.34
            let path = UIBezierPath()
            for i in 0..<8 {                                                 // bounded (rule 2)
                let a = CGFloat(i) * .pi / 4 - .pi / 2
                let r = i.isMultiple(of: 2) ? outer : inner                  // alternate tip / waist
                let p = CGPoint(x: c.x + cos(a) * r, y: c.y + sin(a) * r)
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.close()
            UIColor.white.setFill(); path.fill()
            UIColor.black.withAlphaComponent(0.75).setStroke()
            path.lineWidth = 1.0; path.lineJoinStyle = .miter; path.stroke()
        }
    }()

    /// The route-fix star, tinted by WHICH KIND of published restriction the fix carries — the chart
    /// convention this app follows: blue for an altitude, magenta for a speed, and a SPLIT star (blue
    /// left, magenta right) when the fix publishes both.
    ///
    /// Drawn as separate registered images rather than tinted at draw time, because MapLibre's
    /// `iconColor` only applies to a TEMPLATE image and these are drawn artwork — which is also why the
    /// role colouring went on the ident text instead. The colours match `routeWptAlt` / `routeWptSpeed`
    /// so the mark and its own sublabels agree; a fix whose altitude label is cyan gets a cyan mark.
    ///
    /// `plain` is the unrestricted fix and keeps the white star, so the coding reads as "this one has a
    /// restriction" at a glance rather than requiring the pilot to decode four colours.
    enum RouteFixTint: String, CaseIterable {
        case plain, altitude, speed, both
        /// The attribute value the map's icon expression matches on.
        ///
        /// `.plain` keeps the ORIGINAL "rw-fix" name rather than gaining a synonym: an unrestricted fix
        /// gets exactly the mark it always had, so this is additive — nothing that was already correct
        /// changes name, and there is one image per name.
        var glyphName: String { self == .plain ? "rw-fix" : "rw-fix-" + rawValue }
    }

    static func routeFixGlyph(_ tint: RouteFixTint) -> UIImage {
        switch tint {
        case .plain:    return routeFixImg
        case .altitude: return routeFixAltImg
        case .speed:    return routeFixSpdImg
        case .both:     return routeFixBothImg
        }
    }

    /// One star, filled by a caller-supplied routine so the four variants share the geometry exactly —
    /// a second hand-written path would drift from the white one at the first edit.
    private static func routeFixStar(_ fill: (UIBezierPath, CGRect) -> Void) -> UIImage {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let c = CGPoint(x: d / 2, y: d / 2)
            let outer = d / 2 - 1.5, inner = outer * 0.34
            let path = UIBezierPath()
            for i in 0..<8 {                                                 // bounded (rule 2)
                let a = CGFloat(i) * .pi / 4 - .pi / 2
                let r = i.isMultiple(of: 2) ? outer : inner
                let p = CGPoint(x: c.x + cos(a) * r, y: c.y + sin(a) * r)
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.close()
            fill(path, CGRect(x: 0, y: 0, width: d, height: d))
            UIColor.black.withAlphaComponent(0.75).setStroke()
            path.lineWidth = 1.0; path.lineJoinStyle = .miter; path.stroke()
        }
    }

    /// Cyan and magenta, matching MapTheme.routeWptAlt / routeWptSpeed in the day/cockpit palette.
    private static let routeFixAltColor = UIColor(red: 0x4F / 255, green: 0xC3 / 255, blue: 0xF7 / 255, alpha: 1)
    private static let routeFixSpdColor = UIColor(red: 0xE0 / 255, green: 0x40 / 255, blue: 0xFB / 255, alpha: 1)

    private static let routeFixAltImg: UIImage = routeFixStar { path, _ in
        routeFixAltColor.setFill(); path.fill()
    }
    private static let routeFixSpdImg: UIImage = routeFixStar { path, _ in
        routeFixSpdColor.setFill(); path.fill()
    }
    /// BOTH: the star split down the middle — altitude on the left, speed on the right. A single blended
    /// colour would be a third hue the pilot has to learn; a split says "two restrictions" directly.
    private static let routeFixBothImg: UIImage = routeFixStar { path, bounds in
        for (half, colour) in [(CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width / 2, height: bounds.height), routeFixAltColor),
                               (CGRect(x: bounds.midX, y: bounds.minY, width: bounds.width / 2, height: bounds.height), routeFixSpdColor)] {
            guard let ctx = UIGraphicsGetCurrentContext() else { continue }
            ctx.saveGState()
            path.addClip()
            colour.setFill()
            ctx.fill(half)
            ctx.restoreGState()
        }
    }

    static func navaidGlyph(_ type: String) -> UIImage {
        // Order matters: a standalone TACAN or DME provides NO civil VOR azimuth, so it must NOT be drawn
        // with the blue VOR hexagon (that would tell a pilot a VOR exists there). Match those exact types
        // BEFORE the VOR-bearing symbols, and NDB-DME before plain NDB.
        let t = type.uppercased()
        if t == "TACAN"                          { return tacanImg }   // standalone — no VOR hexagon
        if t.contains("VORTAC")                  { return vortacImg }  // VOR + TACAN co-located
        if t.contains("NDB") && t.contains("DME") { return ndbDmeImg }
        if t.contains("NDB")                     { return ndbImg }
        if t == "DME"                            { return dmeImg }     // standalone — no VOR hexagon
        if t.contains("DME")                     { return vordmeImg }  // VOR-DME
        return vorImg                                                  // plain VOR
    }

    /// A regular hexagon path (point up) inscribed in a `d`×`d` box, inset from the edges.
    private static func hexPath(_ d: CGFloat, inset: CGFloat) -> UIBezierPath {
        assert(d > 0, "hexPath: box size must be positive")
        assert(inset >= 0 && inset < d / 2, "hexPath: inset must leave a positive radius")
        let path = UIBezierPath(); let c = CGPoint(x: d / 2, y: d / 2); let r = d / 2 - inset
        for i in 0..<6 {                                                     // bounded (rule 2)
            let a = CGFloat(i) * .pi / 3 - .pi / 2
            let p = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
            if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.close(); return path
    }
    private static func drawHexBase(_ d: CGFloat) {
        assert(d > 0, "drawHexBase: box size must be positive")
        assert(d >= 6, "drawHexBase: too small for the centre dot to render")
        let hex = hexPath(d, inset: 1.5)
        vorBlue.setFill(); hex.fill()
        UIColor.black.setStroke(); hex.lineWidth = 1.5; hex.stroke()
        let dot = UIBezierPath(ovalIn: CGRect(x: d / 2 - 1.4, y: d / 2 - 1.4, width: 2.8, height: 2.8))
        UIColor.white.setFill(); dot.fill()                              // the station dot at the hexagon centre
    }
    private static let vorImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in drawHexBase(d) }
    }()
    private static let vortacImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            drawHexBase(d)
            // Three small solid "ears" on alternating hexagon edges — the TACAN component.
            UIColor.black.setFill()
            let c = CGPoint(x: d / 2, y: d / 2), r = d / 2 - 1.5, e: CGFloat = 2.4
            for i in stride(from: 0, to: 6, by: 2) {
                let a = (CGFloat(i) + 0.5) * .pi / 3 - .pi / 2
                let p = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                UIBezierPath(rect: CGRect(x: p.x - e / 2, y: p.y - e / 2, width: e, height: e)).fill()
            }
        }
    }()
    private static let vordmeImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let box = UIBezierPath(roundedRect: CGRect(x: 0.75, y: 0.75, width: d - 1.5, height: d - 1.5), cornerRadius: 1.5)
            UIColor.black.setStroke(); box.lineWidth = 1; box.stroke()     // the DME box around the VOR hexagon
            let hex = hexPath(d, inset: 3.5)                               // smaller hexagon nested inside the box
            vorBlue.setFill(); hex.fill()
            UIColor.black.setStroke(); hex.lineWidth = 1.25; hex.stroke()
            let dot = UIBezierPath(ovalIn: CGRect(x: d / 2 - 1.2, y: d / 2 - 1.2, width: 2.4, height: 2.4))
            UIColor.white.setFill(); dot.fill()
        }
    }()
    private static func drawNdb(_ d: CGFloat) {
        let core = UIBezierPath(ovalIn: CGRect(x: d / 2 - 2.5, y: d / 2 - 2.5, width: 5, height: 5))
        ndbMagenta.setFill(); core.fill()
        let rr = d / 2 - 1.75                                             // stippled ring of dots (NDB convention)
        for i in 0..<10 {                                                 // bounded (rule 2)
            let a = CGFloat(i) * .pi / 5
            let p = CGPoint(x: d / 2 + rr * cos(a), y: d / 2 + rr * sin(a))
            UIBezierPath(ovalIn: CGRect(x: p.x - 0.7, y: p.y - 0.7, width: 1.4, height: 1.4)).fill()
        }
    }
    private static let ndbImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in drawNdb(d) }
    }()
    private static let ndbDmeImg: UIImage = {   // NDB stipple inside the DME box
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let box = UIBezierPath(roundedRect: CGRect(x: 0.75, y: 0.75, width: d - 1.5, height: d - 1.5), cornerRadius: 1.5)
            UIColor.black.setStroke(); box.lineWidth = 1; box.stroke()
            drawNdb(d)
        }
    }()
    // Standalone TACAN — the military distance/bearing beacon. NO VOR hexagon (it carries no civil VOR
    // azimuth): a dark trefoil of three "ears" around a centre dot.
    private static let tacanImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let tacBlue = UIColor(red: 0.20, green: 0.40, blue: 0.55, alpha: 1)
            let c = CGPoint(x: d / 2, y: d / 2), r = d / 2 - 3, e: CGFloat = 3.2
            tacBlue.setFill(); UIColor.black.setStroke()
            for i in 0..<3 {                                              // bounded (rule 2)
                let a = CGFloat(i) * 2 * .pi / 3 - .pi / 2
                let p = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                let ear = UIBezierPath(ovalIn: CGRect(x: p.x - e / 2, y: p.y - e / 2, width: e, height: e))
                ear.fill(); ear.lineWidth = 1; ear.stroke()
            }
            let dot = UIBezierPath(ovalIn: CGRect(x: d / 2 - 1.6, y: d / 2 - 1.6, width: 3.2, height: 3.2))
            tacBlue.setFill(); dot.fill(); UIColor.black.setStroke(); dot.lineWidth = 1; dot.stroke()
        }
    }()
    // Standalone DME — distance only, NO VOR hexagon: a plain rounded box with a centre dot.
    private static let dmeImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let box = UIBezierPath(roundedRect: CGRect(x: 2, y: 2, width: d - 4, height: d - 4), cornerRadius: 1.5)
            UIColor(red: 0.20, green: 0.40, blue: 0.55, alpha: 1).setStroke(); box.lineWidth = 1.75; box.stroke()
            let dot = UIBezierPath(ovalIn: CGRect(x: d / 2 - 1.4, y: d / 2 - 1.4, width: 2.8, height: 2.8))
            UIColor(red: 0.20, green: 0.40, blue: 0.55, alpha: 1).setFill(); dot.fill()
        }
    }()
    private static let airportImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let ring = UIBezierPath(ovalIn: CGRect(x: 1.25, y: 1.25, width: d - 2.5, height: d - 2.5))
            UIColor(red: 0.91, green: 0.47, blue: 0.98, alpha: 1).setFill(); ring.fill()
            UIColor.black.setStroke(); ring.lineWidth = 1.5; ring.stroke()
        }
    }()
    // GPS/RNAV fix — the chart convention is a small triangle (a filled blue △ with a black border here).
    private static let fixImg: UIImage = {
        let d = glyphSize
        return UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { _ in
            let path = UIBezierPath()
            let inset: CGFloat = 1.5
            path.move(to: CGPoint(x: d / 2, y: inset))                       // apex
            path.addLine(to: CGPoint(x: d - inset, y: d - inset))            // bottom-right
            path.addLine(to: CGPoint(x: inset, y: d - inset))               // bottom-left
            path.close()
            vorBlue.setFill(); path.fill()
            UIColor.black.setStroke(); path.lineWidth = 1.5; path.lineJoinStyle = .round; path.stroke()
        }
    }()
}

/// An enroute airway polyline — carries its ident so the renderer and the tap probe can identify it.
/// The flight-recorder breadcrumb polyline — a distinct subclass so the renderer types it (translucent
/// orange) rather than treating it as the magenta filed route.
final class TrackPolyline: MKPolyline {}

/// A stretch of the filed route out of glide of every runway (`RouteGlideExposure`) — its own subclass so
/// the renderer draws it as the striped band rather than as the magenta route.
final class GlideGapPolyline: MKPolyline {}

/// The RainViewer precipitation-radar tile overlay — a distinct subclass so the renderer draws it
/// translucent (not as an opaque chart layer). RainViewer tiles use a standard {z}/{x}/{y} URL template,
/// BUT the free tier only serves real radar up to z7 — beyond that it returns a placeholder tile with
/// "Zoom Level Not Supported" baked into the IMAGE (verified: z8+ tiles are byte-identical placeholders),
/// which tiled that error text across the whole chart at normal zoom. So: never request past z7; instead
/// crop+upscale the deepest real tile (the exact GIBS-smoke overzoom pattern — radar is blobby, upscales fine).
final class RadarTileOverlay: MKTileOverlay {
    static let maxNativeZ = 7            // RainViewer serves placeholders past this (empirically verified)
    static let maxOverzoom = 9           // draw radar (upscaled from z7) through ~z16 — never blank on zoom-in

    override init(urlTemplate: String?) {
        super.init(urlTemplate: urlTemplate)
        canReplaceMapContent = false     // draws OVER the chart, never replaces it
        tileSize = CGSize(width: 256, height: 256)
        minimumZ = 1
        // maximumZ well past native so MapKit KEEPS requesting deep tiles (which we overzoom below) instead
        // of dropping the overlay when the chart is zoomed in past the radar's native z7 — the "radar unloads
        // when I zoom in" report. Beyond this ceiling MapKit upscales the deepest crop itself (still drawn).
        maximumZ = Self.maxNativeZ + Self.maxOverzoom
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        assert(path.z >= 0, "tile zoom non-negative")
        // At or below native, fetch the RainViewer tile directly (default template behaviour).
        guard path.z > Self.maxNativeZ else { super.loadTile(at: path, result: result); return }
        // Past native: ALWAYS fetch the z7 ancestor + crop the sub-rect (self-contained — never returns nil,
        // so the radar is persistent at every zoom instead of vanishing past a cap).
        let dz = path.z - Self.maxNativeZ
        let scale = 1 << dz                                          // sub-tiles per ancestor edge
        let sub = 256.0 / Double(scale)                             // sub-tile size in the ancestor's pixels
        let src = (ax: path.x >> dz, ay: path.y >> dz, sub: sub,
                   ox: Double(path.x % scale) * sub, oy: Double(path.y % scale) * sub)
        assert(src.sub > 0, "overzoom sub-rect positive")
        let ancestor = MKTileOverlayPath(x: src.ax, y: src.ay, z: Self.maxNativeZ,
                                         contentScaleFactor: path.contentScaleFactor)
        super.loadTile(at: ancestor) { data, err in
            guard let data, let img = UIImage(data: data) else { result(data, err); return }
            result(GIBSTileOverlay.overzoomCrop(img, src: src, opaque: false), nil)   // false: keep transparency
        }
    }
}

final class AirwayPolyline: MKPolyline {
    var ident = ""
    var area = "USA"       // ARINC area — carried to the tap card so the MEA lookup is region-correct
}

/// The airway's ident label, placed at the geometry's midpoint (one per airway in view).
final class AirwayLabelAnnotation: NSObject, MKAnnotation {
    let ident: String
    let coordinate: CLLocationCoordinate2D
    init(ident: String, coord: CLLocationCoordinate2D) { self.ident = ident; self.coordinate = coord }
}

/// Small slate-blue capsule with the airway ident ("V1", "J121") — decorative, yields to everything.
final class AirwayLabelView: MKAnnotationView {
    private let label = UILabel()
    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        frame = CGRect(x: 0, y: 0, width: 44, height: 14)
        label.frame = bounds
        label.textAlignment = .center
        label.font = .monospacedSystemFont(ofSize: 9, weight: .bold)
        label.textColor = .white
        label.backgroundColor = UIColor(red: 0.42, green: 0.58, blue: 0.86, alpha: 0.85)
        label.layer.cornerRadius = 4
        label.layer.masksToBounds = true
        label.layer.borderColor = UIColor.black.cgColor
        label.layer.borderWidth = 0.75
        addSubview(label)
        displayPriority = .defaultLow
        collisionMode = .rectangle
        isEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(ident: String) { label.text = ident }
}

extension ChartMapView.Coordinator {
    /// Distance from `p` to the segment a–b in screen points (the airway tap test). Pure.
    static func segmentDist(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let abx = Double(b.x - a.x), aby = Double(b.y - a.y)
        let apx = Double(p.x - a.x), apy = Double(p.y - a.y)
        let len2 = abx * abx + aby * aby
        let t = len2 > 0 ? min(max((apx * abx + apy * aby) / len2, 0), 1) : 0
        let cx = Double(a.x) + t * abx, cy = Double(a.y) + t * aby
        return hypot(Double(p.x) - cx, Double(p.y) - cy)
    }
}

extension BBox {
    /// The visible region grown by `margin` (a fraction of the span) so context layers extend a little
    /// past the screen edge and don't pop in during a pan.
    init(region r: MKCoordinateRegion, margin: Double) {
        let dLat = r.span.latitudeDelta * (0.5 + margin)
        let dLon = r.span.longitudeDelta * (0.5 + margin)
        self.init(minLat: r.center.latitude - dLat, minLon: r.center.longitude - dLon,
                  maxLat: r.center.latitude + dLat, maxLon: r.center.longitude + dLon)
    }
}

fileprivate extension Coord {
    var clCoordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}
