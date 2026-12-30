// EXPERIMENTAL — branch experimental/maplibre-migration. DO NOT MERGE.
//
// A tiny loopback HTTP tile server that bridges our offline `.mbtiles` chart packs to MapLibre. MapLibre's
// raster source wants an http(s) `{z}/{x}/{y}` URL template; our charts live in local SQLite MBTiles. So we
// serve them from 127.0.0.1: MapLibre requests http://127.0.0.1:<port>/{z}/{x}/{y}, and we answer from the
// mounted `MBTilesReader`s (WebP transcoded to PNG, since the MapLibre binary may not decode WebP). This is
// the standard "MBTiles → MapLibre on iOS" technique and is what lets the FAA charts render offline, in the
// cockpit, on the globe.

import Foundation
import Network
import UIKit
import MapKit

/// Serves chart tiles from the currently-mounted MBTiles packs over loopback HTTP. Thread-safe: the tile
/// lookup runs on the listener's queue; `readersProvider` is a closure so the server always serves whatever
/// packs are mounted right now (they change as the user pans / switches layers).
final class MBTilesHTTPServer {
    private var listener: NWListener?
    // CONCURRENT: MapLibre fires many parallel tile requests when filling a region. MBTilesReader is opened
    // FULLMUTEX (thread-safe reads) and the reader-array swap is NSLock-guarded, so tiles can decode/upscale
    // in parallel instead of serializing behind one another on a single serial queue.
    private let queue = DispatchQueue(label: "commsight.mbtiles.http", attributes: .concurrent)
    private(set) var port: UInt16 = 0
    // The mounted packs, handed over from the main actor (ChartStore is @MainActor) and read under the
    // lock on the listener's background queue. MBTilesReader is opened FULLMUTEX so its own tile queries
    // are thread-safe; only the array swap needs guarding.
    private let lock = NSLock()
    private var readers: [MBTilesReader] = []
    // Bounded, self-evicting cache of ready-to-serve PNG bytes keyed "packID/z/x/y", so a re-requested tile
    // skips the SQLite read + WebP transcode / overzoom upscale (mirrors the MKMapView path's shared cache).
    // NSCache is thread-safe, so it needs no extra locking on the concurrent queue.
    private let pngCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>(); c.totalCostLimit = 48 * 1024 * 1024; return c
    }()

    init() {}

    /// Most charts a single tile can straddle. Three sectionals meet at a corner; four is slack.
    /// Compositing is bounded by this so a mis-catalogued pack set cannot turn one tile request into an
    /// unbounded decode storm on the tile thread.
    static let maxSeamLayers = 4

    /// How far up the pyramid a sparse pack may be filled in from. Four levels is a 16x magnification —
    /// past that the parent carries so little of the requested area that serving nothing is honester.
    static let maxAncestorSteps = 4

    /// Push the current chart packs (call from the main actor whenever they change).
    func setReaders(_ r: [MBTilesReader]) { lock.lock(); readers = r; lock.unlock() }
    private func currentReaders() -> [MBTilesReader] { lock.lock(); defer { lock.unlock() }; return readers }

    // The GLOBE base satellite reader, served on a SEPARATE "/sat/{z}/{x}/{y}" path so it renders as its own
    // opaque bottom layer — the chart layer's transparent collars then composite over satellite, not the sea.
    private var satelliteReader: MBTilesReader?
    func setSatelliteReader(_ r: MBTilesReader?) { lock.lock(); satelliteReader = r; lock.unlock() }
    private func currentSatelliteReader() -> MBTilesReader? { lock.lock(); defer { lock.unlock() }; return satelliteReader }

    // The bundled per-layer chart bases (vfr / ifrlow / ifrhigh), each served on its OWN
    // "/base/<name>/{z}/{x}/{y}" path so the map can keep a raster layer per base permanently loaded and switch
    // between them by opacity alone — no reader swap, no tile re-request, so changing chart layer is instant.
    private var baseReaders: [String: MBTilesReader] = [:]
    func setBaseReaders(_ m: [String: MBTilesReader]) { lock.lock(); baseReaders = m; lock.unlock() }
    private func currentBaseReader(_ name: String) -> MBTilesReader? {
        lock.lock(); defer { lock.unlock() }; return baseReaders[name]
    }

    // The LZ (off-field landability) risk raster, served on "/lz/<signature>/{z}/{x}/{y}". Unlike
    // every other path here it is not a stored tile: the provider composites fact planes through
    // the aircraft-compiled ruleset on demand, and caches inside itself.
    //
    // The SIGNATURE rides in the PATH, never as a query string, for two reasons: this parser splits
    // on "/" and ".", so "?v=..." would corrupt the y component; and putting it in the path means a
    // changed aircraft or theme produces a different URL, so MapLibre's own tile cache cannot serve
    // a pixel scored for the previous aircraft. A stale signature 404s and draws as nothing.
    private var lzProvider: ((String, Int, Int, Int) -> Data?)?
    func setLZProvider(_ p: ((String, Int, Int, Int) -> Data?)?) {
        lock.lock(); lzProvider = p; lock.unlock()
    }
    private func currentLZProvider() -> ((String, Int, Int, Int) -> Data?)? {
        lock.lock(); defer { lock.unlock() }; return lzProvider
    }

    // The "where not to go" map, on "/avoid/<signature>/{z}/{x}/{y}": rendered per request from the
    // national mask (`AvoidTileRenderer`), the theme and the cover switch carried in the signature for
    // the same cache reason as /lz/.
    private var avoidProvider: ((String, Int, Int, Int) -> Data?)?
    func setAvoidProvider(_ p: ((String, Int, Int, Int) -> Data?)?) {
        lock.lock(); avoidProvider = p; lock.unlock()
    }
    private func currentAvoidProvider() -> ((String, Int, Int, Int) -> Data?)? {
        lock.lock(); defer { lock.unlock() }; return avoidProvider
    }

    /// Start the loopback listener WITHOUT blocking the caller. `onReady` is invoked on the MAIN queue with
    /// the bound port once the listener reaches `.ready` (or 0 on failure) — the caller installs the MapLibre
    /// style then. This replaces the old synchronous `DispatchSemaphore.wait(timeout: 2)`, which parked the
    /// MAIN thread (Coordinator.init runs on it) for up to 2s while the listener bound a port.
    func start(onReady: @escaping (UInt16) -> Void) {
        guard listener == nil else { if port > 0 { onReady(port) }; return }
        do {
            let params = NWParameters.tcp
            params.requiredInterfaceType = .loopback            // 127.0.0.1 only — never leaves the device
            let l = try NWListener(using: params, on: .any)     // OS picks a free port
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let p = l.port?.rawValue ?? 0
                    self?.port = p
                    DispatchQueue.main.async { onReady(p) }
                case .failed:
                    DispatchQueue.main.async { onReady(0) } // surface the failure instead of a silent 2s stall
                case .cancelled:
                    // An INTENTIONAL stop(), not a bind failure — and the only caller of stop() is the
                    // coordinator's teardown, which runs on EVERY switch away from the Map tab. Reporting
                    // it as port 0 sent the host down the render-stall path, and five of those exhaust the
                    // MapLibre retry budget: a pilot who tabbed to Plates and back a few times silently
                    // lost the shipping engine for the rest of the session — no hold racetracks, no wind
                    // layer, no dark base — with nothing on screen saying why.
                    break
                default: break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch { DispatchQueue.main.async { onReady(0) } }
    }

    func stop() {
        listener?.cancel(); listener = nil; port = 0
        lock.lock(); let open = connections; connections = [:]; lock.unlock()
        for c in open.values { c.cancel() }              // kept-alive connections outlive the listener otherwise
    }

    /// Open connections, so `stop` can close them. Guarded by `lock`.
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// The longest request head accepted. A tile request is ~300 bytes.
    static let maxRequestBytes = 8 * 1024

    // MARK: connection handling

    private func handle(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        lock.lock(); connections[id] = conn; lock.unlock()
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                guard let self else { return }
                self.lock.lock(); self.connections[id] = nil; self.lock.unlock()
                if case .failed = state { conn.cancel() }
            default: break
            }
        }
        conn.start(queue: queue)
        receive(conn, pending: Data())
    }

    /// The end of the first complete request head in `data` (just past its blank line), or nil.
    static func headEnd(_ data: Data) -> Data.Index? { data.range(of: Data("\r\n\r\n".utf8))?.upperBound }

    /// Reads one request, answers it, and reads the next on the same connection. MapLibre asks for hundreds of
    /// tiles at a time; a new TCP connection for each one cost more than reading the tile did.
    private func receive(_ conn: NWConnection, pending: Data) {
        if let end = Self.headEnd(pending) {
            return answer(conn, head: pending[..<end], rest: Data(pending[end...]))
        }
        guard pending.count < Self.maxRequestBytes else { conn.cancel(); return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes) { [weak self] data, _, done, err in
            guard let self, err == nil, let data, !data.isEmpty else { conn.cancel(); return }
            let all = pending + data
            guard !done || Self.headEnd(all) != nil else { conn.cancel(); return }
            self.receive(conn, pending: all)
        }
    }

    private func answer(_ conn: NWConnection, head: Data, rest: Data) {
        guard let request = String(data: head, encoding: .utf8),
              let line = request.split(separator: "\r\n").first else { conn.cancel(); return }
        // "GET /z/x/y HTTP/1.1"
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { respond(conn, status: "400 Bad Request", rest: rest, body: nil); return }
        let path = String(parts[1])
        if path.hasPrefix("/font/") {
            // A range we do not bundle is answered as one with no letters in it. A 404 leaves the map
            // waiting for it for good, and the whole tile with it, over one arrow in one label.
            if let pbf = glyph(forPath: path) ?? Self.emptyGlyphRange(forPath: path) {
                respond(conn, status: "200 OK", contentType: "application/x-protobuf", rest: rest, body: pbf)
            } else {
                respond(conn, status: "404 Not Found", rest: rest, body: nil)
            }
        } else if path.hasPrefix("/avoid/") {
            if let png = avoidTile(forPath: path) {
                respond(conn, status: "200 OK", contentType: "image/png", rest: rest, body: png)
            } else {
                respond(conn, status: "404 Not Found", rest: rest, body: nil)  // clear, no map, or stale sig
            }
        } else if path.hasPrefix("/lz/") {
            if let png = lzTile(forPath: path) {
                respond(conn, status: "200 OK", contentType: "image/png", rest: rest, body: png)
            } else {
                respond(conn, status: "404 Not Found", rest: rest, body: nil)  // no pack / stale sig
            }
        } else if let (tile, mime) = tile(forPath: path) {
            respond(conn, status: "200 OK", contentType: mime, rest: rest, body: tile)
        } else {
            respond(conn, status: "404 Not Found", rest: rest, body: nil)   // no chart coverage here → transparent
        }
    }

    /// The MIME actually served for a tile from `r` at zoom `z`. The overzoom branch composites pixels and
    /// always re-encodes to PNG; the in-range branch serves the pack's own bytes (see the passthrough
    /// in `tile(forPath:)`). Serving the truthful type beats the old hardcoded "image/png" for JPEG/WebP bytes.
    private static func mime(for r: MBTilesReader, z: Int) -> String {
        if z > r.maxZoom { return "image/png" }                     // composited (upscaled) by us
        switch r.format {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        default: return MBTilesTileOverlay.webpNativePassthrough ? "image/webp" : "image/png"
        }
    }

    /// "/lz/<sig>/13/1661/3299" → the composited risk raster, or nil.
    ///
    /// Deliberately does NOT go through `tile(forPath:)` or the shared `pngCache`: the bytes depend
    /// on the aircraft as well as the address, and the compositor owns a cache keyed on both.
    private func lzTile(forPath path: String) -> Data? {
        guard let (sig, z, x, y) = Self.lzPath(path) else { return nil }
        guard let provider = currentLZProvider() else { return nil }
        return provider(sig, z, x, y)
    }

    private func avoidTile(forPath path: String) -> Data? {
        guard let (sig, z, x, y) = Self.signedPath(path, root: "avoid") else { return nil }
        guard let provider = currentAvoidProvider() else { return nil }
        return provider(sig, z, x, y)
    }

    /// Pure parser for the LZ path, factored out so it is testable without opening a socket.
    /// Returns nil unless the shape is exactly ["lz", signature, z, x, y] with a plausible zoom.
    static func lzPath(_ path: String) -> (String, Int, Int, Int)? { signedPath(path, root: "lz") }

    /// ["<root>", signature, z, x, y] → its parts, for any signed raster route (/lz/, /avoid/).
    static func signedPath(_ path: String, root: String) -> (String, Int, Int, Int)? {
        let comps = path.split(separator: "/").map(String.init)
        guard comps.count >= 5, comps[0] == root else { return nil }
        let sig = comps[1]
        guard !sig.isEmpty, sig.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        let tail = comps.suffix(3).map { $0.split(separator: ".").first.map(String.init) ?? $0 }
        guard let z = Int(tail[0]), let x = Int(tail[1]), let y = Int(tail[2]) else { return nil }
        guard z >= 0, z <= 24, x >= 0, y >= 0 else { return nil }
        guard x < (1 << z), y < (1 << z) else { return nil }
        return (sig, z, x, y)
    }

    /// "/8/74/97" or "/8/74/97.png" → tile bytes + MIME from the first pack that has it. Bounded scan.
    private func tile(forPath path: String) -> (Data, String)? {
        let comps = path.split(separator: "/").map { $0.split(separator: ".").first.map(String.init) ?? String($0) }
        guard comps.count >= 3, let z = Int(comps[comps.count - 3]),
              let x = Int(comps[comps.count - 2]), let y = Int(comps[comps.count - 1]) else { return nil }
        // "/sat/" → the dedicated satellite base reader ONLY (its own bottom layer); "/base/<name>/" → that one
        // bundled chart base (its own always-loaded layer). Everything else scans the mounted chart packs.
        // Satellite/bases have their own minZoom; z>maxZoom overzooms as usual.
        let readers: [MBTilesReader]
        if comps.first == "sat" {
            readers = currentSatelliteReader().map { [$0] } ?? []
        } else if comps.first == "base", comps.count >= 5 {
            readers = currentBaseReader(comps[1]).map { [$0] } ?? []
        } else {
            readers = currentReaders()
        }
        assert(readers.count <= 64, "unexpectedly many chart packs mounted")
        assert(z >= 0 && z <= 24, "tile: out-of-range zoom")

        // A tile claimed by MORE THAN ONE pack is a MOSAIC SEAM, and picking one of them is wrong.
        // Every chart is cut to its own neatline by charts/build_chart.sh ("outside-cutline pixels
        // become transparent (alpha 0) so adjacent charts show through — the seamless-mosaic trick"),
        // so at a seam BOTH packs hold the same tile and NEITHER is complete: measured at the San
        // Antonio / Houston boundary, z9/118/297 is 37 % opaque in one pack and 49 % in the other.
        // Returning either leaves a transparent column one tile wide, and what shows through it is the
        // bundled base underneath at maxzoom 7 — the same chart magnified 4-32x. That is the reported
        // "strips of land which remain very low resolution", and it is structural, not a loading delay.
        if readers.count >= 2, let seam = compositeSeam(readers: readers, z: z, x: x, y: y) { return seam }

        // TWO PASSES: every pack that has this tile NATIVELY before any pack that would have to upscale
        // for it. First-match-wins across a mixed set let a shallow pack answer with a blurred guess
        // while a deeper pack sitting later in the array held the real thing — the same class of defect
        // as the seam above, just from a different direction.
        for pass in 0..<2 {                                              // bounded (rule 2)
            if let hit = scan(readers: readers, z: z, x: x, y: y, allowOverzoom: pass == 1) { return hit }
        }
        return nil
    }

    /// One pass of the reader scan. `allowOverzoom == false` considers only packs that hold the tile at
    /// its own zoom; the second pass admits the upscalers.
    private func scan(readers: [MBTilesReader], z: Int, x: Int, y: Int,
                      allowOverzoom: Bool) -> (Data, String)? {
        assert(z >= 0 && z <= 24, "scan: out-of-range zoom")
        for r in readers.prefix(64) {                                    // bounded (rule 2)
            let ceiling = allowOverzoom ? r.maxZoom + MBTilesTileOverlay.overzoomLevels : r.maxZoom
            guard z >= r.minZoom, z <= ceiling else { continue }
            if !allowOverzoom && z > r.maxZoom { continue }
            let key = "\(r.packID)/\(allowOverzoom ? "o" : "n")/\(z)/\(x)/\(y)" as NSString
            if let hit = pngCache.object(forKey: key) {
                if hit.length == 0 { continue }        // cached NEGATIVE (this pack has no such tile) → try the next
                return (hit as Data, Self.mime(for: r, z: z))
            }
            let out: Data?
            if z > r.maxZoom {
                // Past the pack's data: upscale the deepest ancestor tile (same math as the MKMapView path,
                // MBTilesTileOverlay.overzoomedTile) so the chart stays visible on close-in/approach zoom
                // instead of vanishing to bare OSM. Without this the +overzoomLevels band was dead allowance.
                out = Self.overzoomedPNG(reader: r, z: z, x: x, y: y)
            } else if let raw = r.tileData(z: z, x: x, y: y) {           // reader flips XYZ→TMS internally
                if r.format == "png" || r.format == "jpg" || r.format == "jpeg" {
                    out = raw
                } else if MBTilesTileOverlay.webpNativePassthrough {
                    // Serve WebP AS-IS. ImageIO has decoded WebP since iOS 14 (deployment target is 17) and the
                    // shipped MapLibre imports CGImageSourceCreateWithData with zero libwebp symbols, so it goes
                    // through ImageIO too — the decoder sniffs the bytes. Transcoding here inflated every tile
                    // 6.9-8.5x and cost 4-8ms, paid on all three always-loaded bases, and blew the 48MB
                    // pngCache (~26MB of WebP becomes ~200MB of PNG). The MapKit path already ships this
                    // passthrough A/B-verified; `atc.chartCompat` remains the escape hatch for both.
                    // NOTE: only this in-range branch can pass through — the overzoom branch composites pixels.
                    out = raw
                } else {
                    // WebP → PNG for MapLibre. A DECODE FAILURE must NOT be served as a mislabeled image/png
                    // (a permanent blank square) nor cached — return no-tile so MapLibre treats it as no coverage.
                    out = UIImage(data: raw)?.pngData()
                }
            } else if allowOverzoom, let ancestor = Self.ancestorPNG(reader: r, z: z, x: x, y: y) {
                // A SPARSE pack: the tile is inside the declared zoom range but simply is not there.
                // The terrain relief is built this way deliberately — it only carries its deepest level
                // where there is terrain worth the bytes, and flat country is left to be magnified from
                // a shallower one, which for flat country is indistinguishable. Without this fallback a
                // missing deep tile is a HOLE rather than a smooth parent, so the pack could only ever
                // be dense. Second pass only, so a genuine neighbour-pack miss is still tried first.
                out = ancestor
            } else {
                out = nil                                                // this pack lacks the tile; try the next
            }
            if let out {
                pngCache.setObject(out as NSData, forKey: key, cost: out.count)
                return (out, Self.mime(for: r, z: z))
            }
            // Cache the miss (empty sentinel) so an uncovered tile isn't re-scanned via SQLite every request
            // (a pan over open water re-requests the same empties constantly). NSCache still bounds growth.
            pngCache.setObject(NSData(), forKey: key, cost: 1)
        }
        return nil
    }

    /// Cache key for a composited seam tile — distinct from any single pack's key.
    private static func seamKey(_ ids: [String], _ z: Int, _ x: Int, _ y: Int) -> NSString {
        "seam:\(ids.joined(separator: "+"))/\(z)/\(x)/\(y)" as NSString
    }

    /// One pack's contribution to a seam tile: its own tile (`magnify == nil`), or — for a pack that
    /// stops shallower than the requested level — its deepest tile plus the sub-rect to magnify.
    struct SeamClaim {
        let raw: Data
        let magnify: (sub: Double, ox: Double, oy: Double)?
        var isNative: Bool { magnify == nil }
    }

    /// Which packs contribute to tile z/x/y, in draw order (TOPMOST FIRST): every pack holding the
    /// tile natively, then every pack that can only magnify an ancestor for it. Pure apart from the
    /// `fetch` closure (a BLOB read), so the ordering rule can be pinned by a test without SQLite.
    ///
    /// The magnified claimants are the reason this exists. The sectionals do NOT share a depth: the
    /// southern charts reach z12 and the northern ones stop at z11 (Mercator scale grows with
    /// latitude, and the build picks the base zoom from raster resolution), and the IFR-low enroute
    /// set is split the same way. Along every z11/z12 boundary — Omaha/Kansas City, Chicago/St Louis,
    /// Cheyenne/Denver, Salt Lake City/Las Vegas, … — the "faa" source declares maxzoom 12, so the map
    /// asks for z12, and only the deeper pack holds those tiles. Counting native tiles alone, that is
    /// ONE claimant, "not a seam", and the deeper pack's neatline-trimmed tile was served by itself:
    /// measured, St Louis z12/1047/1546 is 66 % opaque while Chicago's z11 parent over it is 100 %.
    /// The missing third showed the bundled z7 base, magnified 32x — a strip one tile wide along the
    /// whole join that never sharpened however long the chart sat there.
    ///
    /// Natives are always drawn ABOVE magnified layers, so a magnified pixel can only ever show
    /// through a native tile's transparent collar — the blur cannot spread over real detail.
    ///
    /// A pack that is IN range but simply lacks the tile also claims, with its nearest ancestor — the
    /// build drops wholly transparent tiles, so just past a z12 pack's neatline there can be no z12
    /// tile while its z11 parent (transparent over that quarter) still exists. Without this claim that
    /// tile had one claimant, the shallower neighbour, and `scan`'s sparse-pack fallback could answer
    /// first with the deeper pack's transparent magnified parent — a hole whose presence depended on
    /// reader order. Measured: 4 such tiles on the Kansas City / Omaha join. `nearby` gates the
    /// ancestor walk (up to `maxAncestorSteps` reads) to packs whose bounds touch the tile, so a miss
    /// in a pack hundreds of miles away costs nothing; native reads are never gated.
    static func seamClaims(packs: [(minZoom: Int, maxZoom: Int, nearby: Bool)], z: Int, x: Int, y: Int,
                           fetch: (Int, Int, Int, Int) -> Data?) -> [SeamClaim] {
        assert(z >= 0 && z <= 24, "seamClaims: out-of-range zoom")
        var native: [SeamClaim] = [], magnified: [SeamClaim] = []
        for (i, p) in packs.prefix(64).enumerated() {                    // bounded (rule 2)
            guard z >= p.minZoom else { continue }
            if z <= p.maxZoom {
                if let raw = fetch(i, z, x, y) { native.append(SeamClaim(raw: raw, magnify: nil)); continue }
                guard p.nearby else { continue }
                for step in 1...maxAncestorSteps where z - step >= p.minZoom {   // bounded (rule 2)
                    guard let a = MBTilesTileOverlay.ancestorSource(z: z, x: x, y: y, step: step),
                          let raw = fetch(i, z - step, a.ax, a.ay) else { continue }
                    let sub = 256.0 / Double(1 << step)
                    magnified.append(SeamClaim(raw: raw, magnify: (sub, Double(a.ox) * sub, Double(a.oy) * sub)))
                    break
                }
            } else if z <= p.maxZoom + MBTilesTileOverlay.overzoomLevels,
                      let src = MBTilesTileOverlay.overzoomSource(z: z, x: x, y: y, maxZoom: p.maxZoom),
                      let raw = fetch(i, p.maxZoom, src.ax, src.ay) {
                magnified.append(SeamClaim(raw: raw, magnify: (src.sub, src.ox, src.oy)))
            }
        }
        let all = Array((native + magnified).prefix(maxSeamLayers))
        assert(all.count <= maxSeamLayers, "seamClaims: unbounded seam stack")
        return all
    }

    /// Alpha-composite the packs that cover this tile, natives on top (see `seamClaims`).
    ///
    /// Returns nil for the ordinary case — fewer than two packs cover the tile — so the single-pack fast
    /// path and its WebP passthrough are untouched and this costs nothing away from a seam.
    private func compositeSeam(readers: [MBTilesReader], z: Int, x: Int, y: Int) -> (Data, String)? {
        // Decided ONCE per tile and remembered, because the scan below costs a BLOB read per pack and
        // the overwhelming majority of tiles are not seams. The key covers the whole mounted set, so
        // mounting or unmounting a pack naturally invalidates it.
        let decision = Self.seamKey(readers.map(\.packID), z, x, y)
        if let hit = pngCache.object(forKey: decision) {
            return hit.length == 0 ? nil : (hit as Data, "image/png")    // empty = known NOT a seam
        }
        let packs = Array(readers.prefix(64))
        let tileRect = MBTilesTileOverlay.tileRect(z: z, x: x, y: y)
        let claims = Self.seamClaims(packs: packs.map { ($0.minZoom, $0.maxZoom, $0.bounds.intersects(tileRect)) },
                                     z: z, x: x, y: y) {
            i, tz, tx, ty in packs[i].tileData(z: tz, x: tx, y: ty)
        }
        // Two claimants, at least one of them real. Two MAGNIFIED claimants (a z11/z11 join asked for at
        // z12 because a z12 pack is mounted elsewhere) is the same hole one level down, so it counts too.
        guard claims.count >= 2 else {
            pngCache.setObject(NSData(), forKey: decision, cost: 1)      // not a seam — never scan again
            return nil
        }
        assert(claims.count <= Self.maxSeamLayers, "compositeSeam: unbounded seam stack")

        let images = claims.compactMap { UIImage(data: $0.raw) }
        // A decode failure must not silently drop a chart out of the stack: fall back to the ordinary
        // single-pack path rather than serving a composite that is missing one of its layers.
        guard images.count == claims.count else { return nil }

        // Output at the native tile's pixel size when there is one; a magnified layer never sets it.
        let nativeWidth = zip(claims, images).first(where: { $0.0.isNative })?.1.size.width ?? 256
        let side: CGFloat = max(nativeWidth, 256)
        let fmt = UIGraphicsImageRendererFormat.default(); fmt.scale = 1; fmt.opaque = false
        let out = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: fmt).image { _ in
            // Back to front: the LAST claimant is drawn first so the first (native) pack ends up on top.
            for (claim, img) in zip(claims, images).reversed().prefix(Self.maxSeamLayers) {   // bounded (rule 2)
                img.draw(in: Self.seamDrawRect(claim.magnify, side: side))
            }
        }
        guard let png = out.pngData() else { return nil }
        pngCache.setObject(png as NSData, forKey: decision, cost: png.count)
        return (png, "image/png")
    }

    /// Where to draw one seam layer into a `side`-wide output. A native tile fills it; a magnified
    /// ancestor is placed so its (ox, oy, sub, sub) sub-rect — in the ancestor's 256-unit space, the
    /// same convention as `overzoomSource` — fills it. Independent of the ancestor's pixel size,
    /// because `draw(in:)` maps the whole image onto the rect.
    static func seamDrawRect(_ magnify: (sub: Double, ox: Double, oy: Double)?, side: CGFloat) -> CGRect {
        guard let m = magnify else { return CGRect(x: 0, y: 0, width: side, height: side) }
        assert(m.sub > 0, "seamDrawRect: non-positive sub-tile size")
        let k = side / CGFloat(m.sub)                                    // output points per ancestor unit
        return CGRect(x: -CGFloat(m.ox) * k, y: -CGFloat(m.oy) * k, width: 256 * k, height: 256 * k)
    }

    /// Upscale the nearest available ANCESTOR of a tile that is missing from a sparse pack.
    ///
    /// Walks up at most `maxAncestorSteps` levels looking for a parent that exists, then crops and
    /// magnifies the relevant quadrant of it. Distinct from `overzoomedPNG`, which handles the
    /// different case of a request BEYOND the pack's declared depth.
    private static func ancestorPNG(reader r: MBTilesReader, z: Int, x: Int, y: Int) -> Data? {
        assert(z >= 0 && z <= 24, "ancestorPNG: out-of-range zoom")
        assert(maxAncestorSteps > 0, "ancestorPNG: no ancestors allowed")
        for step in 1...maxAncestorSteps {                               // bounded (rule 2)
            let az = z - step
            guard az >= r.minZoom else { return nil }
            guard let src = MBTilesTileOverlay.ancestorSource(z: z, x: x, y: y, step: step) else { return nil }
            guard let raw = r.tileData(z: az, x: src.ax, y: src.ay), let img = UIImage(data: raw) else { continue }
            let sub = 1 << step                                          // how many tiles across the parent covers
            let ox = src.ox, oy = src.oy
            let tile: CGFloat = 256
            let fmt = UIGraphicsImageRendererFormat.default(); fmt.scale = 1; fmt.opaque = false
            let out = UIGraphicsImageRenderer(size: CGSize(width: tile, height: tile), format: fmt).image { _ in
                let draw = CGFloat(sub)                                  // magnify the parent by 2^step
                img.draw(in: CGRect(x: -CGFloat(ox) * tile, y: -CGFloat(oy) * tile,
                                    width: img.size.width * draw, height: img.size.height * draw))
            }
            return out.pngData()
        }
        return nil
    }

    /// Upscale the deepest available ancestor tile to cover a z>maxZoom request (mirrors
    /// MBTilesTileOverlay.overzoomedTile; reuses its pure, unit-tested `overzoomSource` math). Bounded.
    private static func overzoomedPNG(reader r: MBTilesReader, z: Int, x: Int, y: Int) -> Data? {
        assert(z > r.maxZoom, "overzoomedPNG called at/below the pack's maxZoom")
        guard let src = MBTilesTileOverlay.overzoomSource(z: z, x: x, y: y, maxZoom: r.maxZoom),
              let raw = r.tileData(z: r.maxZoom, x: src.ax, y: src.ay),
              let img = UIImage(data: raw) else { return nil }
        assert(src.sub > 0, "overzoomedPNG: non-positive sub-tile size")
        let tile: CGFloat = 256
        let fmt = UIGraphicsImageRendererFormat.default(); fmt.scale = 1; fmt.opaque = false
        let outImg = UIGraphicsImageRenderer(size: CGSize(width: tile, height: tile), format: fmt).image { _ in
            let draw = tile / CGFloat(src.sub)                          // == scale factor
            let size = CGSize(width: img.size.width * draw, height: img.size.height * draw)
            img.draw(in: CGRect(x: -CGFloat(src.ox) * draw, y: -CGFloat(src.oy) * draw,
                                width: size.width, height: size.height))
        }
        return outImg.pngData()
    }



    /// "/font/Arial%20Bold/0-255.pbf" → the bundled SDF glyph PBF for that fontstack + range. MapLibre
    /// needs these to render any symbol-layer TEXT; we serve them from the app bundle so labels work offline.
    /// No glyphs, for a well-formed range ("/font/Arial Bold/8448-8703.pbf"); nil for anything else.
    static func emptyGlyphRange(forPath path: String) -> Data? {
        let comps = path.split(separator: "/")
        guard comps.count == 3, comps[0] == "font", comps[2].hasSuffix(".pbf") else { return nil }
        let ends = comps[2].dropLast(4).split(separator: "-").compactMap { Int($0) }
        guard ends.count == 2, ends[0] >= 0, ends[0] % 256 == 0, ends[1] == ends[0] + 255 else { return nil }
        return Data()
    }

    private func glyph(forPath path: String) -> Data? {
        let comps = path.split(separator: "/")     // ["font", "<fontstack>", "<range>.pbf"]
        guard comps.count >= 3 else { return nil }
        let fontstack = String(comps[comps.count - 2]).removingPercentEncoding ?? String(comps[comps.count - 2])
        let file = String(comps[comps.count - 1])
        let range = (file.hasSuffix(".pbf") ? String(file.dropLast(4)) : file)
        assert(!fontstack.isEmpty && !range.isEmpty, "glyph: empty fontstack/range")
        guard let url = Bundle.main.url(forResource: range, withExtension: "pbf",
                                        subdirectory: "glyphs/\(fontstack)") else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Sends one answer, then waits for the next request (`rest` is what already arrived of it).
    private func respond(_ conn: NWConnection, status: String, contentType: String = "text/plain",
                         rest: Data, body: Data?) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body?.count ?? 0)\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Connection: keep-alive\r\n\r\n"
        var out = Data(header.utf8)
        if let body { out.append(body) }
        conn.send(content: out, completion: .contentProcessed { [weak self] err in
            guard let self, err == nil else { conn.cancel(); return }
            self.receive(conn, pending: rest)
        })
    }
}
