import Foundation

/// Builds `airspace.json` (Class B/C/D, special-use areas, standing defense TFRs) on the device.
///
/// `Tools/build_airspace_db.py` reads class airspace out of the FAA's shapefile: 150 MB down, 400 MB unpacked,
/// nearly all of it Class E, which the app does not draw. The FAA serves the same rows from the map service
/// `Tools/build_sua.py` already uses, where they can be asked for by class. Checked on cycle 2613: the same 1,287
/// areas with the same names, floors and ceilings. Output has the shape both scripts write.
enum FAAAirspace {
    typealias Failure = FAANavCompiler.Failure

    private static let service = "https://services6.arcgis.com/ssFJjBXIUyZDrSYZ/ArcGIS/rest/services/"
    /// Fixed page counts with room to grow (1,287 and 1,542 rows today). A full LAST page is refused as cut short.
    private static let classPage = 500, classPages = 4, suaPage = 1000, suaPages = 3
    static let tolerance = 0.0015                       // degrees, about 150 m: the scripts' figure
    static let minClass = 800, minSUA = 800             // the scripts' floors: a thin layer must not install
    static let unlimited = 99_999                       // the app shows "UNL"

    private static let layers: [(name: String, filter: String)] = [
        // TYPE_CODE 'CLASS' is US class airspace. Without it the layer adds foreign control zones and TMAs, some
        // labelled B, C or D, with ceilings in flight levels.
        ("Class_Airspace", "CLASS IN ('B','C','D') AND TYPE_CODE='CLASS'"),
        ("Special_Use_Airspace", "COUNTRY='UNITED STATES'"),
        ("National_Defense_Airspace_TFR_Areas", "COUNTRY='UNITED STATES'"),
    ]

    /// Pages of all three layers, then each layer's row count and its description. Those come LAST: if the FAA
    /// reloads a layer while we are paging, the date and count we read are the new ones, and the build is refused
    /// rather than stitched from two cycles. The layers load minutes apart, so each has to answer for itself.
    static let sources: [URL] = {
        func query(_ layer: String, _ q: [(String, String)]) -> URL? {
            var c = URLComponents(string: service + layer + "/FeatureServer/0/query")
            c?.queryItems = (q + [("returnGeometry", "true"), ("outSR", "4326"), ("geometryPrecision", "6"),
                                  ("orderByFields", "OBJECTID"), ("f", "json")]).map { URLQueryItem(name: $0.0, value: $0.1) }
            return c?.url
        }
        let cls = (0..<classPages).map { i in
            query(layers[0].name, [("where", layers[0].filter),
                                     ("outFields", "OBJECTID,CLASS,NAME,LOWER_VAL,UPPER_VAL"), ("maxAllowableOffset", "0.0001"),
                                     ("resultOffset", "\(i * classPage)"), ("resultRecordCount", "\(classPage)")])
        }
        let sua = (0..<suaPages).map { i in
            query(layers[1].name, [("where", layers[1].filter),
                                           ("outFields", "OBJECTID,NAME,TYPE_CODE,LOWER_VAL,LOWER_UOM,LOWER_CODE,UPPER_VAL,UPPER_UOM,UPPER_CODE"),
                                           ("maxAllowableOffset", "0.0001"),
                                           ("resultOffset", "\(i * suaPage)"), ("resultRecordCount", "\(suaPage)")])
        }
        let tfr = query(layers[2].name, [("where", layers[2].filter), ("outFields", "OBJECTID,NAME"),
                                                                ("resultRecordCount", "1000")])
        let counts = layers.map { l -> URL? in
            var c = URLComponents(string: service + l.name + "/FeatureServer/0/query")
            c?.queryItems = [("where", l.filter), ("returnCountOnly", "true"), ("f", "json")].map { URLQueryItem(name: $0.0, value: $0.1) }
            return c?.url
        }
        let abouts = layers.map { URL(string: service + $0.name + "/FeatureServer/0?f=json") }
        return (cls + sua + [tfr] + counts + abouts).compactMap { $0 }
    }()

    /// A cell the service sends as a number in one layer and a string in the other.
    private struct Cell: Decodable {
        let value: Double?
        init(from d: Decoder) throws {
            let c = try d.singleValueContainer()
            if let n = try? c.decode(Double.self) { value = n }
            else if let s = try? c.decode(String.self) { value = Double(s.trimmingCharacters(in: .whitespaces)) }
            else { value = nil }
        }
    }
    private struct Page: Decodable {
        struct Feature: Decodable { let attributes: Attributes; let geometry: Geometry? }
        struct Geometry: Decodable { let rings: [[[Double]]]? }
        struct Attributes: Decodable {
            let OBJECTID: Int, NAME: String?, CLASS: String?, TYPE_CODE: String?
            let LOWER_VAL: Cell?, UPPER_VAL: Cell?
            let LOWER_UOM: String?, LOWER_CODE: String?, UPPER_UOM: String?, UPPER_CODE: String?
        }
        let features: [Feature]                         // absent in an error reply, so an error cannot read as "none"
        let exceededTransferLimit: Bool?
    }
    private struct Count: Decodable { let count: Int }
    private struct About: Decodable {
        struct Editing: Decodable { let dataLastEditDate: Double? }
        let editingInfo: Editing
    }

    /// The cycle a layer loaded at `edited` belongs to. The FAA loads each cycle the day before it takes effect.
    /// Three days' allowance errs towards calling data "next cycle", which is refused, never next cycle's as
    /// today's; longer would mislabel a correction made late in a cycle.
    static func cycle(loadedAt edited: Date) -> FAANavCompiler.Cycle { .inForce(asOf: edited.addingTimeInterval(3 * 86_400)) }

    static func build(_ files: [URL], to out: URL, now: Date = Date()) throws -> String {
        guard files.count == sources.count else { throw Failure.badSource("missing file") }
        func page(_ u: URL) throws -> Page {
            do { return try JSONDecoder().decode(Page.self, from: Data(contentsOf: u)) } catch { throw Failure.badSource("not a feature page") }
        }
        /// Pages must be whole and in sequence: every one full until the last, no row twice.
        func rows(_ urls: ArraySlice<URL>, _ size: Int) throws -> [Page.Feature] {
            var all: [Page.Feature] = [], ended = false
            for u in urls {
                let p = try page(u), more = p.exceededTransferLimit == true
                guard !ended || p.features.isEmpty, !more || p.features.count == size else { throw Failure.lostRows("a short page") }
                ended = !more; all += p.features
            }
            guard ended, Set(all.map(\.attributes.OBJECTID)).count == all.count else { throw Failure.lostRows("pages cut short or overlapping") }
            return all
        }
        let classRows = try rows(files[0..<classPages], classPage)
        let suaRows = try rows(files[classPages..<(classPages + suaPages)], suaPage)
        let tfrRows = try rows(files[(classPages + suaPages)...(classPages + suaPages)], 1000)
        let tail = classPages + suaPages + 1
        for (i, got) in [classRows, suaRows, tfrRows].enumerated() {
            guard let n = try? JSONDecoder().decode(Count.self, from: Data(contentsOf: files[tail + i])).count,
                  n > 0, n == got.count else { throw Failure.lostRows("\(layers[i].name): \(got.count) rows") }
        }
        let loaded = try (0..<layers.count).map { i -> FAANavCompiler.Cycle in
            guard let ms = try? JSONDecoder().decode(About.self, from: Data(contentsOf: files[tail + layers.count + i]))
                .editingInfo.dataLastEditDate else { throw Failure.badSource("undated layer") }
            return cycle(loadedAt: Date(timeIntervalSince1970: ms / 1000))
        }
        let c = loaded[0]
        if loaded.contains(where: { $0.effective != c.effective }) {
            let due = FAANavCompiler.Cycle.inForce(asOf: now).effective            // report the layer that is out of step
            throw Failure.wrongCycle(loaded.first { $0.effective != due }?.effective ?? c.effective)
        }

        // Areas thinner than the drawing tolerance simplify to a line, and the scripts drop them too: one on 2613,
        // a strip beside Fort Lewis. More than a few means the outlines themselves are wrong.
        var slivers = 0
        var cls: [(key: String, row: [String: Any])] = []
        for f in classRows {
            let a = f.attributes
            guard let k = a.CLASS?.trimmingCharacters(in: .whitespaces).uppercased(), ["B", "C", "D"].contains(k) else { throw Failure.badSource("unasked class") }
            let name = String((a.NAME ?? "").trimmingCharacters(in: .whitespaces).prefix(40))
            guard let r = try row(k, name, feet(a.LOWER_VAL?.value, nil, nil, lower: true), feet(a.UPPER_VAL?.value, nil, nil, lower: false),
                                  f.geometry, minPoints: 4) else { slivers += 1; continue }
            cls.append((k + "|" + name, r))
        }
        // By class, then name; equal names keep the FAA's order.
        let ordered = cls.enumerated().sorted { ($0.element.key, $0.offset) < ($1.element.key, $1.offset) }.map(\.element.row)

        var special: [[String: Any]] = []
        for f in suaRows {
            let a = f.attributes, k = (a.TYPE_CODE ?? "").trimmingCharacters(in: .whitespaces).uppercased()
            guard ["R", "P", "W", "A", "MOA", "D"].contains(k) else { continue }
            let name = (a.NAME ?? "").trimmingCharacters(in: .whitespaces)
            guard var r = try row(k, name, feet(a.LOWER_VAL?.value, a.LOWER_UOM, a.LOWER_CODE, lower: true),
                                  feet(a.UPPER_VAL?.value, a.UPPER_UOM, a.UPPER_CODE, lower: false), f.geometry, minPoints: 3)
            else { slivers += 1; continue }
            if let agl = aboveGround(a.LOWER_VAL?.value, a.LOWER_UOM, a.LOWER_CODE) { r["lr"] = agl }
            if let agl = aboveGround(a.UPPER_VAL?.value, a.UPPER_UOM, a.UPPER_CODE) { r["hr"] = agl }
            special.append(r)
        }
        for f in tfrRows {
            let name = (f.attributes.NAME ?? "").trimmingCharacters(in: .whitespaces)
            guard let r = try row("TFR", name, 0, unlimited, f.geometry, minPoints: 3) else { slivers += 1; continue }
            special.append(r)
        }
        guard ordered.count >= minClass, special.count >= minSUA, slivers <= 5 else {
            throw Failure.lostRows("\(ordered.count) class and \(special.count) special-use areas, \(slivers) without an outline")
        }
        try JSONSerialization.data(withJSONObject: ["cycle": c.effective, "from": c.effective, "to": c.expires,
                                                    "sua_fetched": FAANavCompiler.iso(now), "features": ordered + special]).write(to: out)
        return c.effective
    }

    /// An FAA altitude in feet: surface 0, unlimited `unlimited`, flight levels times 100.
    static func feet(_ v: Double?, _ uom: String?, _ code: String?, lower: Bool) -> Int? {
        let code = (code ?? "").uppercased()
        if code == "UNLTD" { return unlimited }
        if lower, code == "SFC" { return 0 }
        guard let v, v.isFinite, abs(v) < 1_000_000 else { return nil }
        if v < 0 { return unlimited }                   // the FAA's -9998
        return Int((uom ?? "").uppercased() == "FL" ? v * 100 : v)
    }

    /// A limit published in feet above the GROUND (R-2602 tops out 1,000 ft above it), or nil when it is the surface
    /// itself or measured from sea level. Written beside `feet`, whose bare number would read as sea level.
    static func aboveGround(_ v: Double?, _ uom: String?, _ code: String?) -> Int? {
        guard (code ?? "").uppercased() == "SFC", (uom ?? "FT").uppercased() == "FT",
              let v, v > 0, v < 1_000_000 else { return nil }
        return Int(v)
    }

    /// nil when nothing of the area is left at drawing tolerance.
    private static func row(_ c: String, _ name: String, _ lo: Int?, _ hi: Int?, _ g: Page.Geometry?, minPoints: Int) throws -> [String: Any]? {
        func round(_ v: Double, _ k: Double) -> Double { (v * k).rounded() / k }
        guard let all = g?.rings, !all.isEmpty,
              all.joined().allSatisfy({ $0.count >= 2 && abs($0[1]) <= 90 && abs($0[0]) <= 180 })
        else { throw Failure.lostRows("no outline for \(name)") }
        let rings = all.compactMap { ring -> [[Double]]? in
            let s = simplify(ring.map { [round($0[1], 1e5), round($0[0], 1e5)] })       // (lon, lat) to (lat, lon)
            return s.count >= minPoints ? s : nil
        }
        let pts = rings.joined()
        guard let a = pts.map({ $0[0] }).min(), let b = pts.map({ $0[0] }).max(),
              let w = pts.map({ $0[1] }).min(), let e = pts.map({ $0[1] }).max() else { return nil }
        return ["c": c, "n": name, "lo": lo.map { $0 as Any } ?? NSNull(), "hi": hi.map { $0 as Any } ?? NSNull(),
                "bb": [round(a, 1e4), round(w, 1e4), round(b, 1e4), round(e, 1e4)], "r": rings]
    }

    /// Douglas-Peucker with the scripts' distance (longitude scaled by latitude). A stack, not recursion: some
    /// rings have thousands of points. Both endpoints are always kept.
    static func simplify(_ p: [[Double]], tolerance: Double = tolerance) -> [[Double]] {
        guard p.count > 2 else { return p }
        var keep = [Bool](repeating: false, count: p.count); keep[0] = true; keep[p.count - 1] = true
        var stack = [(0, p.count - 1)]
        while let (i, j) = stack.popLast() {
            guard j > i + 1 else { continue }
            let kx = cos((p[i][0] + p[j][0]) * 0.5 * .pi / 180)
            let ax = p[i][1] * kx, ay = p[i][0], dx = p[j][1] * kx - ax, dy = p[j][0] - ay, seg = dx * dx + dy * dy
            var far = 0.0, at = i
            for k in (i + 1)..<j {
                let px = p[k][1] * kx, py = p[k][0]
                let t = seg == 0 ? 0 : max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / seg))
                let d = hypot(px - (ax + t * dx), py - (ay + t * dy))
                if d > far { far = d; at = k }
            }
            if far > tolerance { keep[at] = true; stack.append((i, at)); stack.append((at, j)) }
        }
        return zip(p, keep).filter(\.1).map(\.0)
    }
}
