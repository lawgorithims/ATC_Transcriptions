import Foundation

/// An FAA GeoTIFF, decoded to a file-backed pixel buffer.
///
/// WHY NOT ImageIO. It opens these files, but it decodes the whole sheet into memory to draw any of it:
/// measured on a 24,000 x 8,000 enroute chart, about 1 GB. An iPhone kills the app long before that. Here each
/// LZW block is decoded on its own into a memory-mapped scratch file, whose pages the system can write back
/// and drop at will, so the cost is disk rather than memory.
///
/// Supports exactly the two layouts the FAA publishes — 8-bit palette in strips (sectionals) and 8-bit RGB in
/// tiles (enroute), both LZW, both Lambert conformal conic with two parallels — and refuses anything else.
/// A layout change at the FAA must read as "cannot build", never as a subtly misplaced chart.
final class FAARaster {
    enum Failure: Error, Equatable { case notTIFF, unsupported(String), corrupt, io }

    let width: Int, height: Int, channels: Int
    /// 256 RGB triplets for a palette image, empty for RGB.
    let palette: [UInt8]
    let projection: LambertConic
    /// Sheet pixel -> projected metres: E = a + x*b + y*c, N = d + x*e + y*f.
    let geo: (a: Double, b: Double, c: Double, d: Double, e: Double, f: Double)
    let pixels: UnsafePointer<UInt8>

    private let mapping: UnsafeMutableRawPointer
    private let mappedBytes: Int

    deinit { munmap(mapping, mappedBytes) }

    /// Decode `tiff`, using `scratch` as backing store. The scratch file is unlinked at once, so a crash
    /// mid-build cannot leave half a gigabyte behind.
    init(tiff url: URL, scratch: URL, threads: Int, isCancelled: @escaping () -> Bool) throws {
        let file = try Data(contentsOf: url, options: .alwaysMapped)
        let ifd = try TIFFDirectory(file)
        let w = try ifd.int(256), h = try ifd.int(257)
        guard w > 1000, h > 1000, w <= 40_000, h <= 40_000 else { throw Failure.unsupported("size \(w)x\(h)") }
        guard try ifd.int(259) == 5 else { throw Failure.unsupported("compression") }
        guard (try? ifd.int(317)) ?? 1 == 1 else { throw Failure.unsupported("predictor") }
        guard (try? ifd.int(284)) ?? 1 == 1 else { throw Failure.unsupported("planar") }
        let spp = (try? ifd.int(277)) ?? 1, photometric = try ifd.int(262)
        guard try ifd.ints(258).allSatisfy({ $0 == 8 }) else { throw Failure.unsupported("bit depth") }
        var pal: [UInt8] = []
        if photometric == 3, spp == 1 {
            let m = try ifd.ints(320)
            guard m.count == 768 else { throw Failure.unsupported("palette") }
            pal = (0..<256).flatMap { i in [UInt8(clamping: m[i] >> 8), UInt8(clamping: m[256 + i] >> 8), UInt8(clamping: m[512 + i] >> 8)] }
        } else if photometric != 2 || spp != 3 { throw Failure.unsupported("colour model") }

        let tiled = ifd.has(322)
        let bw = tiled ? try ifd.int(322) : w
        let bh = tiled ? try ifd.int(323) : min(h, (try? ifd.int(278)) ?? h)
        // A tile may overhang the sheet, but not by more than one ordinary tile: the block size is multiplied and
        // allocated below.
        guard bw > 0, bh > 0, bw <= w + 4_096, bh <= h + 4_096 else { throw Failure.corrupt }
        let offsets = try ifd.ints(tiled ? 324 : 273), counts = try ifd.ints(tiled ? 325 : 279)
        let across = (w + bw - 1) / bw, down = (h + bh - 1) / bh
        guard offsets.count == across * down, counts.count == offsets.count else { throw Failure.corrupt }

        projection = try LambertConic(ifd); geo = try Self.transform(ifd)
        width = w; height = h; channels = spp; palette = pal

        let bytes = w * h * spp
        let fd = open(scratch.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw Failure.io }
        unlink(scratch.path)                                                  // the descriptor, then the mapping, keep it alive
        defer { close(fd) }
        guard ftruncate(fd, off_t(bytes)) == 0,
              let map = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), map != MAP_FAILED
        else { throw Failure.io }
        mapping = map; mappedBytes = bytes
        let dst = map.assumingMemoryBound(to: UInt8.self)
        pixels = UnsafePointer(dst)

        let bad = Flag()
        file.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            let base = src.bindMemory(to: UInt8.self).baseAddress!
            let blockBytes = bw * bh * spp
            DispatchQueue.concurrentPerform(iterations: threads) { t in
                var lzw = LZWDecoder()
                let tmp = UnsafeMutablePointer<UInt8>.allocate(capacity: blockBytes)
                defer { tmp.deallocate() }
                var i = t
                while i < offsets.count {                                     // bounded by the block count
                    if bad.isSet || (i & 63 < threads && isCancelled()) { bad.set(); return }
                    let row = i / across, col = i % across
                    let rows = min(bh, h - row * bh), cols = min(bw, w - col * bw)
                    let need = tiled ? blockBytes : bw * rows * spp
                    guard offsets[i] >= 0, counts[i] > 0, offsets[i] + counts[i] <= src.count,
                          lzw.decode(base + offsets[i], counts[i], into: tmp, need) else { bad.set(); return }
                    for r in 0..<rows {
                        memcpy(dst + ((row * bh + r) * w + col * bw) * spp, tmp + r * bw * spp, cols * spp)
                    }
                    i += threads
                }
            }
        }
        if bad.isSet { if isCancelled() { throw CancellationError() }; throw Failure.corrupt }
    }

    private static func transform(_ t: TIFFDirectory) throws -> (a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) {
        if t.has(34264) {
            let m = try t.doubles(34264)
            guard m.count == 16 else { throw Failure.corrupt }
            return (m[3], m[0], m[1], m[7], m[4], m[5])
        }
        let s = try t.doubles(33550), p = try t.doubles(33922)
        guard s.count >= 2, p.count == 6, s[0] > 0, s[1] > 0 else { throw Failure.unsupported("georeference") }
        return (p[3] - p[0] * s[0], s[0], 0, p[4] + p[1] * s[1], 0, -s[1])
    }

    /// A one-way "stop" shared by the decode threads.
    final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
        func set() { lock.lock(); v = true; lock.unlock() }
    }
}

/// The first image directory of a classic little- or big-endian TIFF. Every read is bounds-checked.
struct TIFFDirectory {
    private let data: Data, big: Bool
    private var entries: [Int: (type: Int, count: Int, at: Int)] = [:]
    private static let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 12: 8]

    init(_ d: Data) throws {
        guard d.count > 8 else { throw FAARaster.Failure.notTIFF }
        data = d; big = d[d.startIndex] == 0x4D
        guard try u(2, 2) == 42, d[d.startIndex] == d[d.startIndex + 1], big || d[d.startIndex] == 0x49
        else { throw FAARaster.Failure.notTIFF }
        let o = try u(4, 4), n = try u(o, 2)
        for i in 0..<n {
            let e = o + 2 + i * 12, type = try u(e + 2, 2), count = try u(e + 4, 4)
            guard let s = Self.sizes[type] else { continue }
            entries[try u(e, 2)] = (type, count, s * count <= 4 ? e + 8 : try u(e + 8, 4))
        }
    }

    private func u(_ o: Int, _ n: Int) throws -> Int {
        guard o >= 0, o + n <= data.count else { throw FAARaster.Failure.corrupt }
        var v = 0
        for k in 0..<n { v |= Int(data[data.startIndex + o + k]) << (8 * (big ? n - 1 - k : k)) }
        return v
    }
    func has(_ tag: Int) -> Bool { entries[tag] != nil }
    func ints(_ tag: Int) throws -> [Int] {
        guard let e = entries[tag], e.type != 12, let s = Self.sizes[e.type], e.count <= 1 << 20
        else { throw FAARaster.Failure.unsupported("tag \(tag)") }
        return try (0..<e.count).map { try u(e.at + $0 * s, s) }
    }
    func int(_ tag: Int) throws -> Int {
        guard let v = try ints(tag).first else { throw FAARaster.Failure.corrupt }
        return v
    }
    func doubles(_ tag: Int) throws -> [Double] {
        guard let e = entries[tag], e.type == 12, e.count <= 4096 else { throw FAARaster.Failure.unsupported("tag \(tag)") }
        return try (0..<e.count).map { i in
            let hi = try u(e.at + i * 8 + (big ? 0 : 4), 4), lo = try u(e.at + i * 8 + (big ? 4 : 0), 4)
            return Double(bitPattern: UInt64(hi) << 32 | UInt64(lo))
        }
    }
}

/// TIFF's LZW: MSB-first codes of 9 to 12 bits, widening one code early.
struct LZWDecoder {
    private var prefix = [UInt16](repeating: 0, count: 4097)
    private var suffix = [UInt8](repeating: 0, count: 4097)
    private var length = [Int32](repeating: 0, count: 4097)

    init() { for i in 0..<256 { suffix[i] = UInt8(i); length[i] = 1 } }

    /// True only if the block decodes to exactly `need` bytes (or more, which are dropped, as the spec allows).
    mutating func decode(_ src: UnsafePointer<UInt8>, _ n: Int, into dst: UnsafeMutablePointer<UInt8>, _ need: Int) -> Bool {
        prefix.withUnsafeMutableBufferPointer { pre in suffix.withUnsafeMutableBufferPointer { suf in
            length.withUnsafeMutableBufferPointer { len in
                var bits: UInt32 = 0, have = 0, i = 0, width = 9, next = 258, prev = -1, out = 0
                while out < need {
                    while have < width { guard i < n else { return false }; bits = bits << 8 | UInt32(src[i]); i += 1; have += 8 }
                    let code = Int(bits >> UInt32(have - width)) & ((1 << width) - 1); have -= width
                    if code == 257 { return false }                            // ended early
                    if code == 256 { width = 9; next = 258; prev = -1; continue }
                    if prev < 0 { guard code < 256 else { return false }; dst[out] = UInt8(code); out += 1; prev = code; continue }
                    guard code <= next, next <= 4096 else { return false }
                    // The new entry is prev + first byte of (code, or prev itself when code is that entry).
                    let isNew = code == next, known = isNew ? prev : code
                    let L = Int(len[known])
                    var c = known, k = L - 1
                    while k >= 0 { if out + k < need { dst[out + k] = suf[c] }; c = Int(pre[c]); k -= 1 }
                    let first = dst[out]
                    if isNew, out + L < need { dst[out + L] = first }
                    if next < 4096 { pre[next] = UInt16(prev); suf[next] = first; len[next] = len[prev] + 1; next += 1 }
                    out += isNew ? L + 1 : L
                    prev = code
                    if next >= (1 << width) - 1, width < 12 { width += 1 }
                }
                return true
            }
        } }
    }
}

/// Lambert conformal conic, two standard parallels, on the sheet's own ellipsoid.
///
/// Radius depends only on latitude and angle only on longitude, which is what makes compiling a chart on a
/// phone cheap: a tile needs 256 of each, not 65,536 full projections.
struct LambertConic {
    private let e: Double, n: Double, aF: Double, rho0: Double, lon0: Double, fe: Double, fn: Double

    init(a: Double = 6_378_137, inverseFlattening rf: Double = 298.257222101, lat0: Double, lon0: Double,
         sp1: Double, sp2: Double, falseEasting: Double = 0, falseNorthing: Double = 0) {
        let r = Double.pi / 180, f = 1 / rf, e = (2 * f - f * f).squareRoot()
        func m(_ p: Double) -> Double { cos(p) / (1 - e * e * sin(p) * sin(p)).squareRoot() }
        let t1 = Self.t(sp1 * r, e), t2 = Self.t(sp2 * r, e)
        let n = sp1 == sp2 ? sin(sp1 * r) : (log(m(sp1 * r)) - log(m(sp2 * r))) / (log(t1) - log(t2))
        self.e = e; self.n = n; aF = a * m(sp1 * r) / (n * pow(t1, n))
        rho0 = aF * pow(Self.t(lat0 * r, e), n); self.lon0 = lon0 * r; fe = falseEasting; fn = falseNorthing
    }

    init(_ t: TIFFDirectory) throws {
        let dir = try t.ints(34735), vals = try t.doubles(34736)
        guard dir.count >= 4, dir.count >= 4 + dir[3] * 4 else { throw FAARaster.Failure.corrupt }
        var short: [Int: Int] = [:], dbl: [Int: Double] = [:]
        for i in 0..<dir[3] {
            let k = Array(dir[(4 + i * 4)..<(8 + i * 4)])
            if k[1] == 0 { short[k[0]] = k[3] } else if k[1] == 34736, k[3] < vals.count { dbl[k[0]] = vals[k[3]] }
        }
        guard short[3075] == 8 else { throw FAARaster.Failure.unsupported("projection") }
        guard let p1 = dbl[3078], let p2 = dbl[3079], let la = dbl[3085] ?? dbl[3081], let lo = dbl[3084] ?? dbl[3080],
              (20...60).contains(p1), (20...60).contains(p2), (15...60).contains(la), (-130 ... -55).contains(lo)
        else { throw FAARaster.Failure.unsupported("projection parameters") }
        self.init(a: dbl[2057] ?? 6_378_137, inverseFlattening: dbl[2059] ?? 298.257222101, lat0: la, lon0: lo, sp1: p1, sp2: p2,
                  falseEasting: dbl[3086] ?? dbl[3082] ?? 0, falseNorthing: dbl[3087] ?? dbl[3083] ?? 0)
    }

    private static func t(_ p: Double, _ e: Double) -> Double {
        tan(.pi / 4 - p / 2) / pow((1 - e * sin(p)) / (1 + e * sin(p)), e / 2)
    }
    func radius(lat: Double) -> Double { aF * pow(Self.t(lat * .pi / 180, e), n) }
    func angle(lon: Double) -> Double { n * (lon * .pi / 180 - lon0) }
    func project(radius r: Double, sin s: Double, cos c: Double) -> (e: Double, n: Double) { (fe + r * s, fn + rho0 - r * c) }
    func project(lat: Double, lon: Double) -> (e: Double, n: Double) {
        let th = angle(lon: lon); return project(radius: radius(lat: lat), sin: sin(th), cos: cos(th))
    }
}
