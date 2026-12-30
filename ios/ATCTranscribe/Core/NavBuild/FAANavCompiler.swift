import Foundation
import SQLite3

/// Builds the 28-day navigation files on the device from the FAA's own downloads: coded procedures (`cifp`),
/// airports (`apt`), the approach-plate list (`procedures`) and, in `FAAAirspace`, airspace.
///
/// The companion of `FAAChartCompiler`: together they let the app stay current with no server of ours. Each
/// function is a port of the script that builds the hosted file — `Tools/build_cifp.py`, `build_apt.py`,
/// `build_procedures.py` — and must produce the same rows; the reasons behind the odd-looking rules are
/// documented there and not repeated here. CHANGE BOTH TOGETHER. Results still pass through
/// `NavDataUpdate.install`, which verifies them like any download.
enum FAANavCompiler {
    enum Failure: Error, Equatable { case badSource(String), lostRows(String), wrongCycle(String), database }

    // MARK: Cycle and addresses

    /// AIRAC cycle 2607 took effect 9 July 2026 at 0901Z; every other cycle is a multiple of 28 days away.
    private static let anchor = Date(timeIntervalSince1970: 1_783_587_660)

    struct Cycle: Equatable {
        let id: String                  // "2613"
        let effective: String           // "2026-12-24"
        let expires: String

        static func inForce(asOf now: Date) -> Cycle {
            let k = Int((now.timeIntervalSince(anchor) / (28 * 86_400)).rounded(.down))
            let start = anchor.addingTimeInterval(Double(k) * 28 * 86_400)
            // Numbered within the calendar year the cycle takes effect in; a year can hold 13 or 14.
            var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
            let year = cal.component(.year, from: start)
            let day = cal.ordinality(of: .day, in: .year, for: start) ?? 1
            return Cycle(id: String(format: "%02d%02d", year % 100, (day - 1) / 28 + 1),
                         effective: iso(start), expires: iso(start.addingTimeInterval(28 * 86_400)))
        }
    }

    static func iso(_ d: Date) -> String { format(d, "yyyy-MM-dd") }
    private static func format(_ d: Date, _ f: String) -> String {
        let x = DateFormatter()
        x.calendar = Calendar(identifier: .gregorian); x.locale = Locale(identifier: "en_US_POSIX")
        x.timeZone = TimeZone(identifier: "UTC"); x.dateFormat = f
        return x.string(from: d)
    }
    private static func parse(_ s: String, _ f: String) -> Date? {
        let x = DateFormatter()
        x.calendar = Calendar(identifier: .gregorian); x.locale = Locale(identifier: "en_US_POSIX")
        x.timeZone = TimeZone(identifier: "UTC"); x.dateFormat = f; x.isLenient = false
        return x.date(from: s)
    }

    /// The FAA files dataset `d` is built from, about 40 MB for all four.
    static func sources(_ d: NavDataUpdate.Dataset, _ c: Cycle) -> [URL] {
        guard let eff = parse(c.effective, "yyyy-MM-dd") else { return [] }
        let s: [String]
        switch d {
        case .cifp: s = ["https://aeronav.faa.gov/Upload_313-d/cifp/CIFP_\(format(eff, "yyMMdd")).zip"]
        case .procedures: s = ["https://aeronav.faa.gov/d-tpp/\(c.id)/xml_data/d-TPP_Metafile.xml"]
        case .apt:
            // The full subscription is a quarter of a gigabyte. These are the two tables of it we read.
            let base = "https://nfdc.faa.gov/webContent/28DaySub/extra/\(format(eff, "dd_MMM_yyyy"))"
            s = [base + "_APT_CSV.zip", base + "_FRQ_CSV.zip"]
        case .airspace: return FAAAirspace.sources
        }
        return s.compactMap(URL.init(string:))
    }

    /// Build `d` from its downloaded `sources` (same order) into `out`. Blocking: call off the main thread.
    static func build(_ d: NavDataUpdate.Dataset, from src: [URL], cycle: Cycle, workDir: URL, to out: URL) throws {
        guard src.count == sources(d, cycle).count else { throw Failure.badSource("missing file") }
        try? FileManager.default.removeItem(at: out)
        let eff: String
        do {
            switch d {
            case .cifp:
                let txt = workDir.appendingPathComponent("cifp.txt")
                defer { try? FileManager.default.removeItem(at: txt) }
                try FAAZip.extract(src[0], to: txt) { $0.uppercased().hasPrefix("FAACIFP") }
                eff = try cifp(txt, source: sources(d, cycle)[0].absoluteString, to: out)
            case .apt: eff = try apt(airports: src[0], frequencies: src[1], workDir: workDir, to: out)
            case .procedures: eff = try procedures(src[0], to: out)
            case .airspace: eff = try FAAAirspace.build(src, to: out)
            }
            // The file says which cycle it is. If that is not the one asked for, the FAA has moved something.
            guard eff == cycle.effective else { throw Failure.wrongCycle(eff) }
        } catch { try? FileManager.default.removeItem(at: out); throw error }
    }

    // MARK: SQLite

    private final class DB {
        private var db: OpaquePointer?
        init(_ url: URL, _ schema: String) throws {
            guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw Failure.database }
            try exec("PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF;"); try exec(schema); try exec("BEGIN")
        }
        deinit { sqlite3_close_v2(db) }
        func exec(_ s: String) throws { guard sqlite3_exec(db, s, nil, nil, nil) == SQLITE_OK else { throw Failure.database } }
        func insert(_ table: String, _ n: Int) throws -> Insert { try Insert(db, "INSERT INTO \(table) VALUES(\(Array(repeating: "?", count: n).joined(separator: ",")))") }
        func count(_ sql: String) -> Int {
            var st: OpaquePointer?; defer { sqlite3_finalize(st) }
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, sqlite3_step(st) == SQLITE_ROW else { return -1 }
            return Int(sqlite3_column_int64(st, 0))
        }
        func finish(_ meta: [(String, String)]) throws {
            let m = try insert("meta", 2)
            for (k, v) in meta { try m.run([.t(k), .t(v)]) }
            try exec("COMMIT")
        }
    }
    private enum V { case t(String), d(Double?), i(Int?), null }
    private final class Insert {
        private var st: OpaquePointer?
        private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        init(_ db: OpaquePointer?, _ sql: String) throws {
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw Failure.database }
        }
        deinit { sqlite3_finalize(st) }
        func run(_ v: [V]) throws {
            for (k, x) in v.enumerated() {
                let i = Int32(k + 1)
                switch x {
                case .t(let s): sqlite3_bind_text(st, i, s, -1, Self.transient)
                case .d(let n?): sqlite3_bind_double(st, i, n)
                case .i(let n?): sqlite3_bind_int64(st, i, Int64(n))
                case .d(nil), .i(nil), .null: sqlite3_bind_null(st, i)
                }
            }
            defer { sqlite3_reset(st) }
            guard sqlite3_step(st) == SQLITE_DONE else { throw Failure.database }
        }
    }

    private static func stamp(_ source: String, _ cycle: String, _ eff: String, _ exp: String) -> [(String, String)] {
        [("source", source), ("cycle", cycle), ("effective", eff), ("expires", exp),
         ("ingested_at", ISO8601DateFormatter().string(from: Date())), ("builder", "on device")]
    }

    // MARK: Coded procedures (ARINC 424, 132-column records)

    private struct Fix { let lat, lon: Double }

    /// One record. Columns are 0-based and half-open, exactly as the Python slices are written.
    private struct Line {
        let p: UnsafePointer<UInt8>, n: Int
        subscript(_ i: Int) -> UInt8 { i < n ? p[i] : 32 }
        func raw(_ a: Int, _ b: Int) -> String { a < min(b, n) ? String(decoding: UnsafeBufferPointer(start: p + a, count: min(b, n) - a), as: UTF8.self) : "" }
        func text(_ a: Int, _ b: Int) -> String {
            var a = a, b = min(b, n)
            while a < b, p[a] <= 32 { a += 1 }
            while b > a, p[b - 1] <= 32 { b -= 1 }
            return raw(a, b)
        }
        /// Signed fixed-point number; absent stays absent.
        func num(_ a: Int, _ b: Int, _ scale: Double = 1) -> Double? {
            var a = a, b = min(b, n), v = 0
            while a < b, p[a] <= 32 { a += 1 }
            while b > a, p[b - 1] <= 32 { b -= 1 }
            let neg = a < b && p[a] == 45
            if neg { a += 1 }
            guard a < b else { return nil }
            for i in a..<b { guard p[i] >= 48, p[i] <= 57 else { return nil }; v = v * 10 + Int(p[i] - 48) }
            return (neg ? -1 : 1) * Double(v) / scale
        }
        private func digits(_ a: Int, _ k: Int) -> Int? {
            var v = 0
            for i in a..<(a + k) { guard i < n, p[i] >= 48, p[i] <= 57 else { return nil }; v = v * 10 + Int(p[i] - 48) }
            return v
        }
        /// First "N32123456W097123456" in the record.
        var fix: Fix? {
            var i = 0
            while i + 19 <= n {
                defer { i += 1 }
                guard p[i] == 78 || p[i] == 83, p[i + 9] == 69 || p[i + 9] == 87,
                      let la = digits(i + 1, 8), let lo = digits(i + 10, 9) else { continue }
                func deg(_ v: Int) -> Double {
                    Double(v / 1_000_000) + Double(v / 10_000 % 100) / 60 + (Double(v / 100 % 100) + Double(v % 100) / 100) / 3600
                }
                func r6(_ x: Double) -> Double { Double(String(format: "%.6f", x)) ?? x }
                return Fix(lat: r6(p[i] == 83 ? -deg(la) : deg(la)), lon: r6(p[i + 9] == 87 ? -deg(lo) : deg(lo)))
            }
            return nil
        }
    }

    private static let approachType: [Character: String] = [
        "I": "ILS", "X": "LDA", "L": "LOC", "B": "LOC BC", "R": "RNAV (GPS)", "H": "RNAV (RNP)", "P": "GPS", "V": "VOR",
        "D": "VOR/DME", "N": "NDB", "Q": "NDB/DME", "S": "VOR/DME", "G": "IGS", "U": "SDF", "T": "TACAN"]
    private static let circlingType = [
        "RNV": "RNAV (GPS)", "VDM": "VOR/DME", "LBC": "LOC BC", "VOR": "VOR", "LDA": "LDA", "NDB": "NDB", "LOC": "LOC",
        "GPS": "GPS", "SDF": "SDF", "TCN": "TACAN", "ILS": "ILS"]

    /// "H33LX" -> ("RNAV (RNP) X RWY 33L", "33L"). The X/Y/Z must survive: they are different procedures.
    static func approachName(_ ident: String) -> (name: String, runway: String) {
        let c = Array(ident)
        func dig(_ i: Int) -> Bool { i < c.count && c[i].isASCII && c[i].isNumber }
        if let f = c.first, let t = approachType[f] {
            if c.count >= 3, dig(1), dig(2), !dig(3) {
                let side = c.count > 3 && "LCR".contains(c[3]) ? String(c[3]) : ""
                let rwy = String(c[1...2]) + side
                return ("\(t)\(c.count == 5 ? " \(c[4])" : "") RWY \(rwy)", rwy)
            }
            if c.count == 4, dig(1), dig(2), dig(3) { return ("COPTER \(t) \(String(c[1...3]))", "") }
        }
        if let t = circlingType[String(c.prefix(3))] {
            let letter = String(c.dropFirst(3).drop { $0 == "-" }).trimmingCharacters(in: .whitespaces)
            return (letter.isEmpty ? t : "\(t)-\(letter)", "")
        }
        return (ident, "")
    }

    private static func cifp(_ txt: URL, source: String, to out: URL) throws -> String {
        let data = try Data(contentsOf: txt, options: .alwaysMapped)
        return try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) throws -> String in
            guard let base = buf.bindMemory(to: UInt8.self).baseAddress else { throw Failure.badSource("empty") }
            var lines: [Line] = []; lines.reserveCapacity(450_000)
            var s = 0
            while s < buf.count {
                let e = memchr(base + s, 10, buf.count - s).map { UnsafeRawPointer($0) - UnsafeRawPointer(base) } ?? buf.count
                lines.append(Line(p: base + s, n: e > s && base[e - 1] == 13 ? e - s - 1 : e - s)); s = e + 1
            }
            guard let h = lines.first, h.raw(0, 5) == "HDR01", let cyc = h.num(35, 39).map({ String(format: "%04d", Int($0)) })
            else { throw Failure.badSource("no cycle in the header") }

            let P = UInt8(ascii: "P"), D = UInt8(ascii: "D"), E = UInt8(ascii: "E"), A = UInt8(ascii: "A")
            let C = UInt8(ascii: "C"), N = UInt8(ascii: "N"), R = UInt8(ascii: "R"), F = UInt8(ascii: "F")
            // Pass 1: every fix, by ident, by airport and by region. First record wins in each.
            var fixes: [String: Fix] = [:], terminal: [String: Fix] = [:], region: [String: Fix] = [:]
            func add(_ d: inout [String: Fix], _ k: String, _ f: Fix) { if d[k] == nil { d[k] = f } }
            func key(_ a: String, _ b: String) -> String { a + "|" + b }
            for l in lines where l.n >= 40 {
                let sec = l[4], s5 = l[5], s12 = l[12]
                guard sec == E || sec == P || sec == D else { continue }
                if sec == E, s5 == A {
                    if let f = l.fix { let i = l.text(13, 18); if !i.isEmpty { add(&fixes, i, f) } }
                } else if sec == P, s5 == C || s12 == C {
                    guard let f = l.fix else { continue }
                    let i = l.text(13, 18), a = l.text(6, 10)
                    if !i.isEmpty { if !a.isEmpty { add(&terminal, key(a, i), f) }; add(&fixes, i, f) }
                } else if sec == D {
                    guard let f = l.fix else { continue }
                    let i = l.text(13, 17), r = l.text(19, 21)
                    if !i.isEmpty { if !r.isEmpty { add(&region, key(i, r), f) }; add(&fixes, i, f) }
                } else if sec == P, s5 == N || s12 == N {
                    guard let f = l.fix else { continue }
                    let i = l.text(13, 17), a = l.text(6, 10), r = l.text(10, 12)
                    if !i.isEmpty {
                        if !a.isEmpty { add(&terminal, key(a, i), f) }
                        if !r.isEmpty { add(&region, key(i, r), f) }
                        add(&fixes, i, f)
                    }
                } else if sec == P, s5 == A || s12 == A {
                    if let f = l.fix { let i = l.text(6, 10); if !i.isEmpty { add(&fixes, i, f) } }
                }
            }

            let db = try DB(out, """
                CREATE TABLE procedure(id INTEGER PRIMARY KEY, airport TEXT, kind TEXT, ident TEXT, name TEXT,
                    runway TEXT, transition TEXT, route_type TEXT, incomplete INTEGER DEFAULT 0);
                CREATE TABLE leg(procedure_id INTEGER, seq INTEGER, fix TEXT, lat REAL, lon REAL, leg_type TEXT,
                    course_mag REAL, alt TEXT, alt_desc TEXT, alt2 TEXT, speed_limit INTEGER, vertical_angle REAL,
                    turn TEXT, rnp REAL, wp_desc TEXT, recd_navaid TEXT, rf_lat REAL, rf_lon REAL);
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
                CREATE TABLE ils(airport TEXT, runway TEXT, ident TEXT, freq_mhz REAL, course_mag REAL, lat REAL, lon REAL);
                CREATE TABLE runway(airport TEXT, designator TEXT, lat REAL, lon REAL, bearing_mag REAL, length_ft INTEGER);
                CREATE TABLE airway(area TEXT, ident TEXT, seq INTEGER, fix TEXT, lat REAL, lon REAL, mea INTEGER, maa INTEGER);
                """)
            let awy = try db.insert("airway", 8), proc = try db.insert("procedure", 9), leg = try db.insert("leg", 18)
            let rwy = try db.insert("runway", 6), ils = try db.insert("ils", 7)

            func alt(_ l: Line, _ a: Int, _ b: Int) -> Int? { l.num(a, b).flatMap { $0 > 0 ? Int($0) : nil } }
            for l in lines where l.n >= 98 && l[4] == E && l[5] == R {
                let ident = l.text(13, 18), fix = l.text(29, 34), seq = Int(l.raw(25, 29).filter(\.isNumber))
                guard !ident.isEmpty, !fix.isEmpty, let seq, let c = fixes[fix] else { continue }
                let mea = [alt(l, 83, 88), alt(l, 88, 93)].compactMap { $0 }.max()
                try awy.run([.t(l.text(1, 4)), .t(ident), .i(seq), .t(fix), .d(c.lat), .d(c.lon), .i(mea), .i(alt(l, 93, 98))])
            }

            func rnp(_ l: Line) -> Double? {
                let t = Array(l.text(44, 47).utf8)
                guard t.count == 3, t.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
                let v = Double(Int(t[0] - 48) * 10 + Int(t[1] - 48)) / pow(10, Double(t[2] - 48))
                return Double(String(format: "%.3f", v))
            }
            var ids: [String: Int] = [:], legs = 0
            for l in lines where l.n >= 60 && l[4] == P {
                let sub = l[12], apt = l.text(6, 10)
                if sub == D || sub == E || sub == F {
                    guard l[38] == 48 || l[38] == 49 else { continue }      // 0 and 1 are both real legs
                    let ident = l.text(13, 19), trans = l.text(20, 25), k = "\(apt)|\(sub)|\(ident)|\(trans)"
                    let id: Int
                    if let have = ids[k] { id = have } else {
                        id = ids.count + 1; ids[k] = id
                        let (name, runway) = sub == F ? approachName(ident) : (ident, "")
                        try proc.run([.i(id), .t(apt), .t(sub == D ? "SID" : sub == E ? "STAR" : "IAP"), .t(ident), .t(name),
                                      .t(runway), .t(trans), .t(l.text(19, 20)), .i(0)])
                    }
                    let type = l.text(47, 49), fix = l.text(29, 34)
                    // The builder refuses a file that would lose a leg, and so does this.
                    guard let seq = l.num(26, 29), !type.isEmpty else { throw Failure.lostRows("unreadable leg at \(apt) \(ident)") }
                    let reg = l.text(34, 36)
                    var c: Fix?
                    if !fix.isEmpty {
                        c = l[36] == P ? terminal[key(apt, fix)] ?? region[key(fix, reg)] ?? fixes[fix]
                                       : region[key(fix, reg)] ?? terminal[key(apt, fix)] ?? fixes[fix]
                    }
                    var rf: Fix?
                    if type == "RF", l.n > 116 {
                        let cf = l.text(106, 111)
                        if !cf.isEmpty { rf = region[key(cf, l.text(112, 114))] ?? terminal[key(apt, cf)] ?? fixes[cf] }
                    }
                    let turn = l.text(43, 44), recd = l.text(50, 54)
                    try leg.run([.i(id), .d(seq), .t(fix), .d(c?.lat), .d(c?.lon), .t(type), .d(l.num(70, 74, 10)),
                                 .t(l.text(84, 89)), .t(l.text(82, 83)), .t(l.text(89, 94)), .d(l.num(99, 102)),
                                 .d(l.num(102, 106, 100)), turn.isEmpty ? .null : .t(turn), .d(rnp(l)), .t(l.raw(39, 43)),
                                 recd.isEmpty ? .null : .t(recd), .d(rf?.lat), .d(rf?.lon)])
                    legs += 1
                } else if sub == UInt8(ascii: "G") {
                    let c = l.fix
                    try rwy.run([.t(apt), .t(l.text(13, 18)), .d(c?.lat), .d(c?.lon), .d(l.num(27, 31, 10)), .d(l.num(21, 27))])
                } else if sub == UInt8(ascii: "I") {
                    let c = l.fix
                    try ils.run([.t(apt), .t(l.text(27, 32)), .t(l.text(13, 17)), .d(l.num(21, 27, 100)), .d(l.num(51, 55, 10)),
                                 .d(c?.lat), .d(c?.lon)])
                }
            }
            try db.exec("""
                CREATE TABLE terminal_fix(fix TEXT, lat REAL, lon REAL);
                INSERT INTO terminal_fix SELECT DISTINCT fix, lat, lon FROM leg
                    WHERE fix<>'' AND NOT (fix GLOB 'RW[0-9][0-9]*') AND lat IS NOT NULL AND lat<>0;
                CREATE INDEX ix_proc_apt ON procedure(airport); CREATE INDEX ix_leg_proc ON leg(procedure_id);
                CREATE INDEX ix_ils_apt ON ils(airport); CREATE INDEX ix_rwy_apt ON runway(airport);
                CREATE INDEX ix_awy_ident ON airway(ident); CREATE INDEX ix_awy_lat ON airway(lat);
                CREATE INDEX ix_tfix_lat ON terminal_fix(lat);
                """)
            // Far below any real cycle (about 190,000 legs), far above a file cut short or re-laid-out.
            guard db.count("SELECT COUNT(*) FROM leg") == legs, legs > 100_000 else { throw Failure.lostRows("only \(legs) legs") }
            guard let y = Int(cyc.prefix(2)), let k = Int(cyc.suffix(2)) else { throw Failure.badSource("cycle \(cyc)") }
            let eff = anchor.addingTimeInterval(Double((k - 7) + (y - 26) * 13) * 28 * 86_400)
            try db.finish(stamp("FAA CIFP (ARINC 424-18), public domain", cyc, iso(eff), iso(eff.addingTimeInterval(28 * 86_400)))
                          + [("source_url", source), ("records_rejected", "0")])
            return iso(eff)
        }
    }

    // MARK: Airports (NASR CSV)

    /// Walk a CSV (RFC 4180: quoted fields, doubled quotes, line breaks inside quotes), handing back the wanted
    /// columns of every row. A missing column is an error: silently reading it as blank would erase, say, every
    /// runway length in the country the day the FAA renames a heading.
    private static func csv(_ url: URL, _ want: [String], row: ([String]) throws -> Void) throws -> Int {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        return try data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var i = b.count >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF ? 3 : 0
            var at: [Int] = [], rows = 0, width = 0                 // at[column] = position in `want`, or -1
            while i < b.count {
                var out = [String](repeating: "", count: want.count), header: [String] = [], col = 0, end = false
                while !end {
                    let keep = at.isEmpty || (col < at.count && at[col] >= 0)
                    var text = ""
                    if i < b.count, b[i] == 34 {
                        i += 1; var a = i, part: [UInt8] = []
                        while true {
                            guard i < b.count else { throw Failure.badSource("unterminated quote") }
                            if b[i] != 34 { i += 1; continue }
                            if i + 1 < b.count, b[i + 1] == 34 { if keep { part += b[a...i] }; i += 2; a = i; continue }
                            if keep { text = part.isEmpty ? String(decoding: b[a..<i], as: UTF8.self) : String(decoding: part + b[a..<i], as: UTF8.self) }
                            i += 1; break
                        }
                    }
                    let a = i
                    while i < b.count, b[i] != 44, b[i] != 10, b[i] != 13 { i += 1 }
                    if keep, i > a { text += String(decoding: b[a..<i], as: UTF8.self) }
                    if at.isEmpty { header.append(text) } else if keep { out[at[col]] = text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    col += 1
                    if i < b.count, b[i] == 44 { i += 1 } else {
                        if i < b.count, b[i] == 13 { i += 1 }
                        if i < b.count, b[i] == 10 { i += 1 }
                        end = true
                    }
                }
                if at.isEmpty {
                    at = header.map { want.firstIndex(of: $0) ?? -1 }; width = header.count
                    if let gone = want.first(where: { !$0.hasPrefix("?") && !header.contains($0) }) { throw Failure.badSource("no column \(gone)") }
                } else if col == width { try row(out); rows += 1 } else if col > 1 { throw Failure.badSource("ragged row \(rows)") }
            }
            return rows
        }
    }

    private static func apt(airports: URL, frequencies: URL, workDir: URL, to out: URL) throws -> String {
        let db = try DB(out, """
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE airport(ident TEXT, icao TEXT, name TEXT, city TEXT, state TEXT, lat REAL, lon REAL, elev_ft REAL,
                mag_var TEXT, artcc TEXT, ownership TEXT, use TEXT, status TEXT, tower TEXT, beacon TEXT, fuel TEXT,
                tpa_ft REAL, sectional TEXT, site_type TEXT, far139 TEXT);
            CREATE TABLE runway(ident TEXT, designator TEXT, length_ft REAL, width_ft REAL, surface TEXT, condition TEXT,
                lights TEXT, gross_wt_sw REAL, gross_wt_dw REAL, gross_wt_dtw REAL, gross_wt_ddtw REAL, pcn TEXT);
            CREATE TABLE runway_end(ident TEXT, designator TEXT, end_id TEXT, true_align REAL, lat REAL, lon REAL, elev_ft REAL,
                tdze_ft REAL, displaced_ft REAL, tora_ft REAL, toda_ft REAL, asda_ft REAL, lda_ft REAL, vgsi TEXT,
                app_lights TEXT, vgsi_angle REAL, tch_ft REAL, markings TEXT, markings_cond TEXT, obstn_type TEXT,
                obstn_hgt_ft REAL, obstn_dist_ft REAL, obstn_slope REAL, right_traffic TEXT, centreline_lights TEXT,
                tdz_lights TEXT, lahso_ald_ft REAL, lahso_lat REAL, lahso_lon REAL);
            CREATE TABLE frequency(ident TEXT, freq TEXT, use TEXT, sectorization TEXT, facility TEXT);
            """)
        let tmp = workDir.appendingPathComponent("table.csv")
        defer { try? FileManager.default.removeItem(at: tmp) }
        /// "#" marks a number column; the rest are text. "?PCN": the FAA now calls this PCN_PCR_NUMBER, and
        /// build_apt.py still asks for the old name, so it is blank in the hosted file too. Nothing reads it.
        func load(_ zip: URL, _ member: String, _ table: String, _ cols: [String], skip: (([String]) -> Bool)? = nil,
                  see: (([String]) -> Void)? = nil) throws -> Int {
            try FAAZip.extract(zip, to: tmp) { ($0 as NSString).lastPathComponent.uppercased() == member }
            let numeric = cols.map { $0.hasPrefix("#") }, names = cols.map { $0.replacingOccurrences(of: "#", with: "") }
            let ins = try db.insert(table, cols.count - (see == nil ? 0 : 1))
            return try csv(tmp, names) { r in
                see?(r)
                if skip?(r) == true { return }
                var v = zip2(r, numeric)
                if see != nil { v.removeLast() }
                // A position needs both halves, or it is no position.
                for (i, n) in names.enumerated() where n.hasPrefix("LAT_") && i + 1 < v.count {
                    if case .d(let a) = v[i], case .d(let b) = v[i + 1], a == nil || b == nil { v[i] = .null; v[i + 1] = .null }
                }
                try ins.run(v)
            }
        }
        func zip2(_ r: [String], _ numeric: [Bool]) -> [V] {
            zip(r, numeric).map { $1 ? .d($0.isEmpty ? nil : Double($0)) : .t($0) }
        }
        var eff = ""
        let a = try load(airports, "APT_BASE.CSV", "airport",
            ["ARPT_ID", "ICAO_ID", "ARPT_NAME", "CITY", "STATE_CODE", "#LAT_DECIMAL", "#LONG_DECIMAL", "#ELEV", "MAG_VARN",
             "RESP_ARTCC_ID", "OWNERSHIP_TYPE_CODE", "FACILITY_USE_CODE", "ARPT_STATUS", "TWR_TYPE_CODE", "BCN_LENS_COLOR",
             "FUEL_TYPES", "#TPA", "CHART_NAME", "SITE_TYPE_CODE", "FAR_139_TYPE_CODE", "EFF_DATE"],
            see: { if eff.isEmpty { eff = $0[20] } })
        let r = try load(airports, "APT_RWY.CSV", "runway",
            ["ARPT_ID", "RWY_ID", "#RWY_LEN", "#RWY_WIDTH", "SURFACE_TYPE_CODE", "COND", "RWY_LGT_CODE", "#GROSS_WT_SW",
             "#GROSS_WT_DW", "#GROSS_WT_DTW", "#GROSS_WT_DDTW", "?PCN"])
        let e = try load(airports, "APT_RWY_END.CSV", "runway_end",
            ["ARPT_ID", "RWY_ID", "RWY_END_ID", "#TRUE_ALIGNMENT", "#LAT_DECIMAL", "#LONG_DECIMAL", "#RWY_END_ELEV", "#TDZ_ELEV",
             "#DISPLACED_THR_LEN", "#TKOF_RUN_AVBL", "#TKOF_DIST_AVBL", "#ACLT_STOP_DIST_AVBL", "#LNDG_DIST_AVBL", "VGSI_CODE",
             "APCH_LGT_SYSTEM_CODE", "#VISUAL_GLIDE_PATH_ANGLE", "#THR_CROSSING_HGT", "RWY_MARKING_TYPE_CODE",
             "RWY_MARKING_COND", "OBSTN_TYPE", "#OBSTN_HGT", "#DIST_FROM_THR", "#OBSTN_CLNC_SLOPE",
             "RIGHT_HAND_TRAFFIC_PAT_FLAG", "CNTRLN_LGTS_AVBL_FLAG", "TDZ_LGT_AVBL_FLAG", "#LAHSO_ALD",
             "#LAT_LAHSO_DECIMAL", "#LONG_LAHSO_DECIMAL"])
        let f = try load(frequencies, "FRQ.CSV", "frequency",
            ["SERVICED_FACILITY", "FREQ", "FREQ_USE", "SECTORIZATION", "FACILITY_TYPE"], skip: { $0[0].isEmpty || $0[1].isEmpty })
        // Far below any real cycle, far above a file cut short.
        guard a > 15_000, r > 15_000, e > 30_000, f > 20_000 else { throw Failure.lostRows("\(a) airports, \(r) runways, \(e) ends, \(f) frequencies") }
        guard let d = ["yyyy/MM/dd", "MM/dd/yyyy", "yyyy-MM-dd", "dd-MMM-yyyy"].lazy.compactMap({ parse(eff, $0) }).first
        else { throw Failure.badSource("no effective date") }
        try db.exec("""
            CREATE INDEX ix_apt_ident ON airport(ident); CREATE INDEX ix_rwy_ident ON runway(ident);
            CREATE INDEX ix_rwyend_ident ON runway_end(ident); CREATE INDEX ix_frq_ident ON frequency(ident);
            """)
        try db.finish(stamp("FAA NASR 28-day subscription", iso(d), iso(d), iso(d.addingTimeInterval(28 * 86_400))))
        return iso(d)
    }

    // MARK: Approach plates, departures, arrivals, airport diagrams (d-TPP list)

    private static let keepCodes: Set<String> = ["IAP", "DP", "ODP", "STR", "APD", "MIN", "LAH", "HOT", "CVFP", "DVA"]
    private static let regions: [(String, Set<String>)] = [
        ("Northeast", ["ME", "NH", "VT", "MA", "RI", "CT", "NY", "NJ", "PA"]),
        ("Southeast", ["MD", "DE", "DC", "VA", "WV", "NC", "SC", "GA", "FL", "KY", "TN", "AL", "MS", "PR", "VI"]),
        ("North Central", ["OH", "MI", "IN", "IL", "WI", "MN", "IA", "MO", "ND", "SD", "NE", "KS"]),
        ("South Central", ["TX", "OK", "AR", "LA", "NM"]), ("Northwest", ["WA", "OR", "ID", "MT", "WY"]),
        ("Southwest", ["CA", "NV", "UT", "AZ", "CO"]), ("Alaska", ["AK"]), ("Pacific", ["HI", "GU", "MP", "AS"])]

    private final class PlateList: NSObject, XMLParserDelegate {
        var cycle = "", from = "", to = "", airports: [String: [[String: String]]] = [:], stateOf: [String: String] = [:]
        private var state = "", icao = "", plates: [[String: String]] = [], rec: [String: String] = [:], text = ""

        func parser(_ p: XMLParser, didStartElement n: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            func up(_ k: String) -> String { (a[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            switch n {
            case "digital_tpp": cycle = a["cycle"] ?? ""; from = Self.date(a["from_edate"]); to = Self.date(a["to_edate"])
            case "state_code": state = up("ID")
            case "airport_name": icao = (a["icao_ident"] ?? "").isEmpty ? up("apt_ident") : up("icao_ident"); plates = []
            case "record": rec = [:]
            default: break
            }
            text = ""
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
        func parser(_ p: XMLParser, didEndElement n: String, namespaceURI: String?, qualifiedName: String?) {
            switch n {
            case "chart_code", "chart_name", "pdf_name": rec[n] = text.trimmingCharacters(in: .whitespacesAndNewlines)
            case "record":
                let c = (rec["chart_code"] ?? "").uppercased(), name = rec["chart_name"] ?? "", pdf = rec["pdf_name"] ?? ""
                if keepCodes.contains(c), !name.isEmpty, !pdf.isEmpty { plates.append(["c": c, "n": name, "f": pdf]) }
            case "airport_name":
                if !icao.isEmpty, !plates.isEmpty { airports[icao, default: []] += plates; if !state.isEmpty { stateOf[icao] = state } }
            default: break
            }
            text = ""
        }
        /// "0901Z  12/24/26" -> "2026-12-24"
        private static func date(_ s: String?) -> String {
            let p = (s ?? "").split(separator: " ").last?.split(separator: "/") ?? []
            return p.count == 3 ? "20\(p[2])-\(p[0])-\(p[1])" : ""
        }
    }

    private static func procedures(_ xml: URL, to out: URL) throws -> String {
        guard let parser = XMLParser(contentsOf: xml) else { throw Failure.badSource("unreadable") }
        let list = PlateList(); parser.delegate = list
        guard parser.parse(), !list.cycle.isEmpty, !list.from.isEmpty else { throw Failure.badSource("not a plate list") }
        guard list.airports.count > 2_000 else { throw Failure.lostRows("only \(list.airports.count) airports") }
        var reg: [String: [String]] = [:], placed: Set<String> = []
        for (name, states) in regions {
            let ids = list.airports.keys.filter { states.contains(list.stateOf[$0] ?? "") }
            placed.formUnion(ids); if !ids.isEmpty { reg[name] = ids.sorted() }
        }
        let orphans = list.airports.keys.filter { !placed.contains($0) }          // never silently undownloadable
        if !orphans.isEmpty { reg["Pacific"] = Array(Set(reg["Pacific"] ?? []).union(orphans)).sorted() }
        try JSONSerialization.data(withJSONObject: ["cycle": list.cycle, "from": list.from, "to": list.to,
                                                    "airports": list.airports, "regions": reg], options: [.sortedKeys]).write(to: out)
        return list.from
    }
}
