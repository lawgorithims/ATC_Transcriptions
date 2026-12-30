import Foundation
import CoreGraphics
import ImageIO
import SQLite3

/// Turns one FAA raster chart into the same kind of MBTiles pack the chart server publishes, on the device.
///
/// This is the app's independence from its own server. The hosted packs are smaller and quicker to fetch, so
/// they stay the normal path; but they exist only while somebody keeps building and paying for them, and they
/// have silently expired before. The FAA's files are free, public and always current, and this needs nothing
/// else.
///
/// Same steps as `charts/build_chart.sh` — reproject to Web Mercator, trim to the map, tile, add overviews —
/// with two differences. Tiles are JPEG (PNG where part of the tile is transparent) because iOS can read WebP
/// but not write it. And the trim comes from `ChartPanel`.
enum FAAChartCompiler {
    enum Failure: Error, Equatable { case noPanel, empty, encode, database, noSpace }

    /// Overview levels below the base zoom, matching the server packs (z12 base -> z5).
    static let overviews = 7
    static let tile = 256
    /// Room for the decoded sheet (up to 576 MB), the unpacked TIFF and the finished pack.
    static let scratchBytes: Int64 = 1_200_000_000

    struct Result: Equatable { let tiles: Int; let minZoom: Int; let maxZoom: Int; let bytes: Int }

    /// Compile the chart in `zip` to `dst`. Blocking and CPU-heavy: call it off the main thread.
    /// `dst` appears only when the pack is complete, so a kill part-way leaves nothing that looks usable.
    static func compile(zip: URL, tiffNamed name: String?, panel: ChartPanel, cycle: String, to dst: URL,
                        workDir: URL, threads: Int = 4, quality: Double = 0.45,
                        isCancelled: @escaping () -> Bool = { false },
                        progress: @escaping (Double) -> Void = { _ in }) throws -> Result {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        let tiff = workDir.appendingPathComponent("sheet.tif"), partial = workDir.appendingPathComponent("pack.partial")
        defer { try? fm.removeItem(at: tiff); try? fm.removeItem(at: partial) }
        try FAAZip.extract(zip, to: tiff) { f in
            let l = f.lowercased(); return l.hasSuffix(".tif") && (name == nil || l == name!.lowercased() + ".tif")
        }
        if isCancelled() { throw CancellationError() }
        progress(0.05)
        let raster = try FAARaster(tiff: tiff, scratch: workDir.appendingPathComponent("sheet.raw"),
                                   threads: threads, isCancelled: isCancelled)
        try? fm.removeItem(at: tiff)
        progress(0.2)
        let r = try write(raster, panel: panel, cycle: cycle, to: partial, threads: threads, quality: quality,
                          isCancelled: isCancelled) { progress(0.2 + 0.8 * $0) }
        try? fm.removeItem(at: dst)
        try fm.moveItem(at: partial, to: dst)
        return r
    }

    // MARK: Tiling

    private static func write(_ src: FAARaster, panel: ChartPanel, cycle: String, to url: URL, threads: Int, quality: Double,
                              isCancelled: @escaping () -> Bool, progress: @escaping (Double) -> Void) throws -> Result {
        let box = extent(src, panel)
        guard box.e > box.w, box.n > box.s else { throw Failure.empty }
        // The server pack's own base zoom, else the zoom whose pixels are nearest the sheet's.
        let ground = (src.geo.b * src.geo.b + src.geo.e * src.geo.e).squareRoot()
        let mercator = ground / cos((box.n + box.s) / 2 * .pi / 180)
        let zMax = panel.z ?? Int((log2(156_543.033928 / mercator)).rounded()), zMin = max(0, zMax - overviews)
        guard (8...13).contains(zMax) else { throw FAARaster.Failure.unsupported("scale") }

        let db = try PackWriter(url)
        let zRoot = zMax - 4                                                   // 16 x 16 base tiles per unit of work
        let (rx0, ry0) = tileAt(box.w, box.n, zRoot), (rx1, ry1) = tileAt(box.e, box.s, zRoot)
        var roots: [(x: Int, y: Int)] = []
        for y in ry0...ry1 { for x in rx0...rx1 { roots.append((x, y)) } }
        let shared = Shared(roots.count)
        DispatchQueue.concurrentPerform(iterations: threads) { t in
            var i = t
            while i < roots.count {
                if shared.stopped { return }
                if isCancelled() { shared.fail(CancellationError()); return }
                autoreleasepool {
                    do {
                        let top = try pyramid(src, panel, zMax: zMax, zRoot: zRoot, x: roots[i].x, y: roots[i].y,
                                              quality: quality, db: db, cancelled: { shared.stopped || isCancelled() })
                        progress(shared.finish(top, x: roots[i].x, y: roots[i].y))
                    } catch { shared.fail(error) }
                }
                i += threads
            }
        }
        if let e = shared.error { throw e }
        // The last few overview levels span units of work, so they are built once everything below exists.
        var level = shared.tops
        for z in stride(from: zRoot - 1, through: zMin, by: -1) {
            level = try parents(level, z: z, quality: quality, db: db)
        }
        let n = try db.finish(meta: [
            "name": url.deletingPathExtension().lastPathComponent, "type": "baselayer", "version": "1.1", "format": "jpg",
            "bounds": [box.w, box.s, box.e, box.n].map { String(format: "%.6f", $0) }.joined(separator: ","),
            "minzoom": "\(zMin)", "maxzoom": "\(zMax)", "faa_cycle": cycle, "built_by": "device",
        ])
        guard n > 0 else { throw Failure.empty }
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Result(tiles: n, minZoom: zMin, maxZoom: zMax, bytes: bytes)
    }

    /// Lat/lon box of the map area, from a grid over the sheet. No inverse projection is needed: Newton steps on
    /// the forward one converge in a few rounds at chart scale.
    static func extent(_ src: FAARaster, _ panel: ChartPanel) -> (w: Double, s: Double, e: Double, n: Double) {
        var b = (w: 180.0, s: 90.0, e: -180.0, n: -90.0)
        let g = src.geo, steps = 160
        for j in 0...steps {
            var lat = 38.0, lon = -95.0
            for i in 0...steps {
                let px = Double(src.width) * Double(i) / Double(steps), py = Double(src.height) * Double(j) / Double(steps)
                let e = g.a + px * g.b + py * g.c, n = g.d + px * g.e + py * g.f
                for _ in 0..<12 {
                    let p = src.projection.project(lat: lat, lon: lon), h = 1e-4
                    let pa = src.projection.project(lat: lat + h, lon: lon), po = src.projection.project(lat: lat, lon: lon + h)
                    let a11 = (po.e - p.e) / h, a12 = (pa.e - p.e) / h, a21 = (po.n - p.n) / h, a22 = (pa.n - p.n) / h
                    let det = a11 * a22 - a12 * a21, dx = e - p.e, dy = n - p.n
                    guard abs(det) > 1 else { break }
                    lon += (dx * a22 - dy * a12) / det; lat += (dy * a11 - dx * a21) / det
                    lat = min(75, max(5, lat))
                    if abs(dx) + abs(dy) < 0.5 { break }
                }
                guard panel.contains(lat: lat, lon: lon, e: e, n: n) else { continue }
                b = (min(b.w, lon), min(b.s, lat), max(b.e, lon), max(b.n, lat))
            }
        }
        // The grid is up to 1/160 of a sheet coarse; pad by that, then hold to any limit the panel states.
        let dx = (b.e - b.w) / 150, dy = (b.n - b.s) / 150
        let hasTab = panel.add != nil
        return (max(b.w - dx, hasTab ? -180 : panel.w ?? -180), max(b.s - dy, hasTab ? -90 : panel.s ?? -90),
                min(b.e + dx, panel.e ?? 180), min(b.n + dy, panel.n ?? 90))
    }

    private static func tileAt(_ lon: Double, _ lat: Double, _ z: Int) -> (Int, Int) {
        let n = Double(1 << z), r = lat * .pi / 180
        return (Int((lon + 180) / 360 * n), Int((1 - log(tan(r) + 1 / cos(r)) / .pi) / 2 * n))
    }

    /// One root tile and everything beneath it. Works level by level, keeping only half-size copies, so the
    /// working set is 16 MB per thread whatever the chart.
    private static func pyramid(_ src: FAARaster, _ panel: ChartPanel, zMax: Int, zRoot: Int, x: Int, y: Int, quality: Double,
                                db: PackWriter, cancelled: () -> Bool) throws -> Half? {
        var level: [Int: Half] = [:], span = 1 << (zMax - zRoot)
        for ty in 0..<span {
            if cancelled() { throw CancellationError() }
            for tx in 0..<span {
                guard let t = sample(src, panel, z: zMax, x: x * span + tx, y: y * span + ty) else { continue }
                level[ty << 16 | tx] = try t.store(db, z: zMax, x: x * span + tx, y: y * span + ty, quality: quality)
            }
        }
        for z in stride(from: zMax - 1, through: zRoot, by: -1) {
            span /= 2
            var up: [Int: Half] = [:]
            for ty in 0..<span { for tx in 0..<span {
                let kids = [level[(ty * 2) << 16 | (tx * 2)], level[(ty * 2) << 16 | (tx * 2 + 1)],
                            level[(ty * 2 + 1) << 16 | (tx * 2)], level[(ty * 2 + 1) << 16 | (tx * 2 + 1)]]
                guard let t = Pixels(kids) else { continue }
                up[ty << 16 | tx] = try t.store(db, z: z, x: x * span + tx, y: y * span + ty, quality: quality)
            } }
            level = up
        }
        return level[0]
    }

    private static func parents(_ below: [Int: Half], z: Int, quality: Double, db: PackWriter) throws -> [Int: Half] {
        var up: [Int: Half] = [:]
        for k in Set(below.keys.map { (($0 >> 32) / 2) << 32 | (($0 & 0xFFFF_FFFF) / 2) }) {     // `<<` binds tighter than `/`
            let y = k >> 32, x = k & 0xFFFF_FFFF
            let kids = [below[(y * 2) << 32 | (x * 2)], below[(y * 2) << 32 | (x * 2 + 1)],
                        below[(y * 2 + 1) << 32 | (x * 2)], below[(y * 2 + 1) << 32 | (x * 2 + 1)]]
            if let t = Pixels(kids) { up[k] = try t.store(db, z: z, x: x, y: y, quality: quality) }
        }
        return up
    }

    /// Reproject one base tile. Bilinear, so lettering keeps its shape.
    private static func sample(_ src: FAARaster, _ panel: ChartPanel, z: Int, x: Int, y: Int) -> Pixels? {
        let world = Double(tile << z), g = src.geo, W = src.width, H = src.height, spp = src.channels
        var sn = [Double](repeating: 0, count: tile), cs = sn, lons = sn
        for i in 0..<tile {
            lons[i] = (Double(x * tile + i) + 0.5) / world * 360 - 180
            let th = src.projection.angle(lon: lons[i]); sn[i] = sin(th); cs[i] = cos(th)
        }
        let det = g.b * g.f - g.c * g.e
        let ia = g.f / det, ib = -g.c / det, ic = -g.e / det, id = g.b / det
        // Reject a tile that is wholly off the sheet before touching its pixels.
        var any = false
        var out = Pixels()
        for j in 0..<tile {
            let lat = atan(sinh(.pi * (1 - 2 * (Double(y * tile + j) + 0.5) / world))) * 180 / .pi
            let rad = src.projection.radius(lat: lat)
            for i in 0..<tile {
                let p = src.projection.project(radius: rad, sin: sn[i], cos: cs[i])
                let u = (p.e - g.a) * ia + (p.n - g.d) * ib - 0.5, v = (p.e - g.a) * ic + (p.n - g.d) * id - 0.5
                guard u >= 2, v >= 2, u < Double(W - 3), v < Double(H - 3),
                      panel.contains(lat: lat, lon: lons[i], e: p.e, n: p.n) else { continue }
                let x0 = Int(u), y0 = Int(v), fx = Int((u - Double(x0)) * 256), fy = Int((v - Double(y0)) * 256)
                let w00 = (256 - fx) * (256 - fy), w10 = fx * (256 - fy), w01 = (256 - fx) * fy, w11 = fx * fy
                let a = src.pixels + (y0 * W + x0) * spp, b = a + W * spp
                let o = (j * tile + i) * 4
                if spp == 3 {
                    for c in 0..<3 {
                        out.rgba[o + c] = UInt8((Int(a[c]) * w00 + Int(a[3 + c]) * w10 + Int(b[c]) * w01 + Int(b[3 + c]) * w11 + 32_768) >> 16)
                    }
                } else {
                    let k00 = Int(a[0]) * 3, k10 = Int(a[1]) * 3, k01 = Int(b[0]) * 3, k11 = Int(b[1]) * 3
                    src.palette.withUnsafeBufferPointer { q in
                        for c in 0..<3 {
                            out.rgba[o + c] = UInt8((Int(q[k00 + c]) * w00 + Int(q[k10 + c]) * w10 + Int(q[k01 + c]) * w01 + Int(q[k11 + c]) * w11 + 32_768) >> 16)
                        }
                    }
                }
                out.rgba[o + 3] = 255; any = true
            }
        }
        return any ? out : nil
    }

    /// A tile shrunk by half in each direction: one quarter of its parent.
    struct Half { var rgba: [UInt8] }

    struct Pixels {
        var rgba = [UInt8](repeating: 0, count: tile * tile * 4)
        init() {}

        /// Assemble a parent from up to four halves (top-left, top-right, bottom-left, bottom-right).
        init?(_ kids: [Half?]) {
            guard kids.contains(where: { $0 != nil }) else { return nil }
            let h = tile / 2
            for (q, kid) in kids.enumerated() {
                guard let kid else { continue }
                rgba.withUnsafeMutableBufferPointer { d in kid.rgba.withUnsafeBufferPointer { s in
                    for r in 0..<h {
                        memcpy(d.baseAddress! + ((q / 2 * h + r) * tile + q % 2 * h) * 4, s.baseAddress! + r * h * 4, h * 4)
                    }
                } }
            }
        }

        func store(_ db: PackWriter, z: Int, x: Int, y: Int, quality: Double) throws -> Half {
            try db.put(z: z, x: x, y: y, try encoded(quality))
            return half()
        }

        /// Average by coverage, so the transparent side of a border never darkens it.
        private func half() -> Half {
            let h = tile / 2
            var out = [UInt8](repeating: 0, count: h * h * 4)
            rgba.withUnsafeBufferPointer { s in out.withUnsafeMutableBufferPointer { d in
                for y in 0..<h { for x in 0..<h {
                    let a = (y * 2 * tile + x * 2) * 4, o = (y * h + x) * 4
                    var r = 0, g = 0, b = 0, n = 0
                    for p in [a, a + 4, a + tile * 4, a + tile * 4 + 4] where s[p + 3] != 0 {
                        r += Int(s[p]); g += Int(s[p + 1]); b += Int(s[p + 2]); n += 1
                    }
                    if n >= 2 { d[o] = UInt8((r + n / 2) / n); d[o + 1] = UInt8((g + n / 2) / n); d[o + 2] = UInt8((b + n / 2) / n); d[o + 3] = 255 }
                } }
            } }
            return Half(rgba: out)
        }

        private func encoded(_ quality: Double) throws -> Data {
            var opaque = true
            rgba.withUnsafeBufferPointer { b in
                var i = 3
                while i < b.count { if b[i] == 0 { opaque = false; break }; i += 4 }
            }
            let info = opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast   // alpha is only ever 0 or 255
            guard let provider = CGDataProvider(data: Data(rgba) as CFData),
                  let img = CGImage(width: tile, height: tile, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: tile * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: info.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw Failure.encode }
            let data = NSMutableData()
            guard let d = CGImageDestinationCreateWithData(data, (opaque ? "public.jpeg" : "public.png") as CFString, 1, nil)
            else { throw Failure.encode }
            CGImageDestinationAddImage(d, img, opaque ? [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary : nil)
            guard CGImageDestinationFinalize(d) else { throw Failure.encode }
            return data as Data
        }
    }

    /// What the worker threads share. Every access is under the lock.
    private final class Shared: @unchecked Sendable {
        private let lock = NSLock(), total: Int
        private var done = 0
        private(set) var tops: [Int: Half] = [:], error: Error?
        init(_ n: Int) { total = max(1, n) }
        var stopped: Bool { lock.lock(); defer { lock.unlock() }; return error != nil }
        func fail(_ e: Error) { lock.lock(); if error == nil { error = e }; lock.unlock() }
        func finish(_ h: Half?, x: Int, y: Int) -> Double {
            lock.lock(); defer { lock.unlock() }
            if let h { tops[y << 32 | x] = h }
            done += 1; return Double(done) / Double(total)
        }
    }

    /// The MBTiles file. Written without a journal: it is a scratch file until it is complete and renamed.
    final class PackWriter: @unchecked Sendable {
        private var db: OpaquePointer?, st: OpaquePointer?, n = 0
        private let lock = NSLock()
        init(_ url: URL) throws {
            try? FileManager.default.removeItem(at: url)
            guard sqlite3_open(url.path, &db) == SQLITE_OK, exec("""
                PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF;
                CREATE TABLE metadata (name text, value text);
                CREATE TABLE tiles (zoom_level integer, tile_column integer, tile_row integer, tile_data blob);
                BEGIN;
                """), sqlite3_prepare_v2(db, "INSERT INTO tiles VALUES (?,?,?,?)", -1, &st, nil) == SQLITE_OK
            else { throw Failure.database }
        }
        deinit { sqlite3_finalize(st); sqlite3_close(db) }
        private func exec(_ s: String) -> Bool { sqlite3_exec(db, s, nil, nil, nil) == SQLITE_OK }

        func put(z: Int, x: Int, y: Int, _ d: Data) throws {
            lock.lock(); defer { lock.unlock() }
            sqlite3_bind_int(st, 1, Int32(z)); sqlite3_bind_int(st, 2, Int32(x)); sqlite3_bind_int(st, 3, Int32((1 << z) - 1 - y))
            let ok = d.withUnsafeBytes { b -> Bool in
                sqlite3_bind_blob(st, 4, b.baseAddress, Int32(b.count), nil)
                return sqlite3_step(st) == SQLITE_DONE
            }
            sqlite3_reset(st)
            guard ok else { throw sqlite3_errcode(db) == SQLITE_FULL ? Failure.noSpace : Failure.database }
            n += 1
        }
        func finish(meta: [String: String]) throws -> Int {
            for (k, v) in meta.sorted(by: { $0.key < $1.key }) {
                let q = { (s: String) in s.replacingOccurrences(of: "'", with: "''") }
                guard exec("INSERT INTO metadata VALUES ('\(q(k))','\(q(v))')") else { throw Failure.database }
            }
            guard exec("COMMIT; CREATE UNIQUE INDEX tile_index ON tiles (zoom_level, tile_column, tile_row);") else { throw Failure.database }
            sqlite3_finalize(st); st = nil
            guard sqlite3_close(db) == SQLITE_OK else { throw Failure.database }
            db = nil
            return n
        }
    }
}
