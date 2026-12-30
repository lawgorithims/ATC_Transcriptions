import Foundation
import SQLite3

/// Full-text search over the FAR/AIM on the device — the "retrieval" half of the pilot assistant.
///
/// WHY BM25 OVER SQLITE FTS5. The corpus is a few thousand passages of regulatory English, and the
/// questions name the things the passages are about ("lost comms", "night fuel", "Class C"). Keyword
/// ranking with field weights finds those reliably, explains itself, runs in milliseconds on any
/// device, and needs no model download. A semantic rerank can be layered on top later if the golden
/// set (`ReferenceRetrievalGoldenTests`) shows it pays for itself.
///
/// The index is derived data: rebuilt from `FARAIMLibrary` whenever its content changes, never edited.

// MARK: - Chunks

/// Where a passage opens in the reader.
enum ReferenceTarget: Hashable, Sendable {
    /// FAR: the part id ("14-91") and section number ("91.155").
    case far(part: String, section: String)
    /// AIM: the paragraph number ("6-4-2").
    case aim(paragraph: String)

    var encoded: String {
        switch self {
        case .far(let p, let s): return "far|\(p)|\(s)"
        case .aim(let a): return "aim|\(a)"
        }
    }

    init?(encoded: String) {
        let f = encoded.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        switch (f.first, f.count) {
        case ("far", 3): self = .far(part: f[1], section: f[2])
        case ("aim", 2): self = .aim(paragraph: f[1])
        default: return nil
        }
    }
}

/// One retrievable passage.
struct ReferenceChunk: Hashable, Sendable, Identifiable {
    /// Unique: the citation, plus "#n" when a long passage is split.
    let id: String
    /// What the pilot reads and the model must cite: "14 CFR 91.155(c)", "AIM 6-4-2".
    let citation: String
    /// "Basic VFR weather minimums" / "Transponder Operation During Two-way Communications Failure".
    let title: String
    let text: String
    let target: ReferenceTarget
}

struct ReferenceHit: Hashable, Sendable {
    let chunk: ReferenceChunk
    /// FTS5 bm25: more NEGATIVE is better. Kept raw; only order matters to callers.
    let score: Double
}

/// Splits the stored FAR/AIM into passages a few hundred words long, each with an exact citation.
enum ReferenceChunker {
    /// Passages longer than this are split; shorter sections stay whole so their context survives.
    static let targetChars = 1_400
    /// Raise when the same stored text would be split or cited differently, so indexes are rebuilt.
    static let version = 2

    static func chunks(far parts: [CFRDocument], aim: AIMTextIndex?) -> [ReferenceChunk] {
        var out: [ReferenceChunk] = []
        for doc in parts {
            for s in doc.sections { out += chunks(section: s, part: doc.part) }
        }
        if let aim {
            for p in aim.pages.flatMap(\.paragraphs) { out += chunks(aim: p) }
        }
        return out
    }

    /// A FAR section: whole if short; otherwise one passage per top-level paragraph ((a), (b) …),
    /// each carrying the section's opening text so "(c)" is never read without its subject.
    static func chunks(section s: CFRSection, part: RegulationPart) -> [ReferenceChunk] {
        let paras = s.paragraphs.map(CFRSection.plain)
        let base = s.isAppendix ? "\(part.title) CFR Part \(part.part), \(s.number)" : "\(part.title) CFR \(s.number)"
        let target = ReferenceTarget.far(part: part.id, section: s.number)
        let whole = paras.joined(separator: "\n")
        if whole.count <= targetChars || s.isAppendix && paras.count < 3 {
            return [ReferenceChunk(id: base, citation: base, title: s.title, text: whole, target: target)]
        }
        let levels = CFRIndent.levels(s.paragraphs)
        var groups: [(designator: String?, lines: [String])] = []
        var preamble: [String] = []
        for (i, p) in paras.enumerated() {
            if levels[i] == 1 {
                groups.append((CFRIndent.designator(s.paragraphs[i]), [p]))
            } else if groups.isEmpty {
                preamble.append(p)
            } else {
                groups[groups.count - 1].lines.append(p)
            }
        }
        guard !groups.isEmpty else { return split(base, title: s.title, text: whole, target: target) }
        let lead = preamble.joined(separator: "\n")
        var out: [ReferenceChunk] = []
        for g in groups {
            let cite = g.designator.map { "\(base)(\($0))" } ?? base
            let body = (lead.isEmpty ? "" : lead + "\n") + g.lines.joined(separator: "\n")
            out += split(cite, title: s.title, text: body, target: target)
        }
        return out
    }

    static func chunks(aim p: AIMParagraph) -> [ReferenceChunk] {
        split("AIM \(p.id)", title: p.title, text: p.text, target: .aim(paragraph: p.id))
    }

    /// Breaks text longer than ~2× the target at sentence ends, keeping the citation on every piece.
    static func split(_ citation: String, title: String, text: String, target: ReferenceTarget) -> [ReferenceChunk] {
        guard text.count > targetChars * 2 else {
            return [ReferenceChunk(id: citation, citation: citation, title: title, text: text, target: target)]
        }
        var pieces: [String] = []
        var current = ""
        text.enumerateSubstrings(in: text.startIndex..., options: [.bySentences, .substringNotRequired]) { _, range, _, _ in
            current += text[range]
            if current.count >= targetChars { pieces.append(current); current = "" }
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if current.count < targetChars / 3, !pieces.isEmpty { pieces[pieces.count - 1] += current } else { pieces.append(current) }
        }
        return pieces.enumerated().map { i, t in
            ReferenceChunk(id: i == 0 ? citation : "\(citation)#\(i + 1)", citation: citation, title: title,
                           text: t.trimmingCharacters(in: .whitespacesAndNewlines), target: target)
        }
    }
}

// MARK: - Index

/// The FTS5 table and its queries. Thread-safe (SQLite serialized mode); open once and share.
final class ReferenceIndex: @unchecked Sendable {
    private let db: OpaquePointer
    /// Content stamp the index was built from (see `FARAIMLibrary.referenceStamp`).
    let stamp: String
    let count: Int

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    /// Citation and title hits outrank body hits: a question naming "Class C" wants § 3-2-4 "Class C
    /// Airspace", not every paragraph that mentions it.
    private static let rank = "bm25(chunks, 8.0, 4.0, 1.0)"

    private init(db: OpaquePointer, stamp: String, count: Int) {
        self.db = db; self.stamp = stamp; self.count = count
    }

    deinit { sqlite3_close_v2(db) }

    /// Writes a fresh index to `url` (replacing any existing file atomically) and opens it.
    static func build(_ chunks: [ReferenceChunk], stamp: String, at url: URL) throws -> ReferenceIndex {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".building")
        try? FileManager.default.removeItem(at: tmp)
        try write(chunks, stamp: stamp, to: tmp)
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tmp, to: url)
        guard let index = open(url) else { throw IndexError.open }
        return index
    }

    /// Writes the table in its own scope so the write handle is closed exactly once, before the file
    /// is moved and reopened read-only.
    private static func write(_ chunks: [ReferenceChunk], stamp: String, to tmp: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(tmp.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db = handle else { sqlite3_close_v2(handle); throw IndexError.open }
        defer { sqlite3_close_v2(db) }
        try exec(db, """
            PRAGMA journal_mode = OFF;
            CREATE VIRTUAL TABLE chunks USING fts5(citation, title, body, id UNINDEXED, target UNINDEXED, display UNINDEXED,
                                                   tokenize = 'porter unicode61 remove_diacritics 2');
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
            BEGIN;
            """)
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO chunks (citation, title, body, id, target, display) VALUES (?,?,?,?,?,?)", -1, &st, nil) == SQLITE_OK
        else { throw IndexError.sql(String(cString: sqlite3_errmsg(db))) }
        for c in chunks {
            for (i, v) in [Self.searchable(c.citation), c.title, c.text, c.id, c.target.encoded, c.citation].enumerated() {
                sqlite3_bind_text(st, Int32(i + 1), v, -1, SQLITE_TRANSIENT)
            }
            guard sqlite3_step(st) == SQLITE_DONE else { sqlite3_finalize(st); throw IndexError.sql(String(cString: sqlite3_errmsg(db))) }
            sqlite3_reset(st)
        }
        sqlite3_finalize(st)
        try exec(db, "INSERT INTO meta VALUES ('stamp', '\(stamp.replacingOccurrences(of: "'", with: "''"))'); COMMIT; INSERT INTO chunks(chunks) VALUES('optimize');")
    }

    static func open(_ url: URL) -> ReferenceIndex? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db = handle else { sqlite3_close_v2(handle); return nil }
        let stamp = scalar(db, "SELECT value FROM meta WHERE key = 'stamp'") ?? ""
        let count = Int(scalar(db, "SELECT count(*) FROM chunks") ?? "") ?? 0
        guard count > 0 else { sqlite3_close_v2(db); return nil }
        return ReferenceIndex(db: db, stamp: stamp, count: count)
    }

    /// Best passages for a question, best first. A citation typed in the question ("91.185",
    /// "AIM 6-4-2") is returned first, whatever else matches.
    func search(_ question: String, limit: Int = 6) -> [ReferenceHit] {
        let q = ReferenceQuery(question)
        var hits: [ReferenceHit] = []
        var seen = Set<String>()
        for cite in q.citations {
            // "91.155(b)": that paragraph first, then the section, which is also where a rule short
            // enough to be stored whole is found.
            var forms = [cite]
            if let p = cite.firstIndex(of: "(") { forms.append(String(cite[..<p])) }
            for form in forms {
                for h in run("SELECT display, title, body, id, target, 0 FROM chunks WHERE chunks MATCH ? ORDER BY \(Self.rank), rowid LIMIT 3",
                             "citation : \"\(Self.searchable(form))\"") where seen.insert(h.chunk.id).inserted {
                    hits.append(h)
                }
            }
        }
        guard let expr = q.matchExpression else { return Array(hits.prefix(limit)) }
        // Over-fetch, re-weight, then keep one passage per citation: a long paragraph split into
        // pieces must not fill every slot (AIM 4-1-20 five times answers nothing better than once).
        let ranked = run("SELECT display, title, body, id, target, \(Self.rank) FROM chunks WHERE chunks MATCH ? ORDER BY \(Self.rank) LIMIT ?",
                         expr, limit: limit * 8)
            .map { ReferenceHit(chunk: $0.chunk, score: $0.score * (q.aboutSchools ? 1 : Self.weight($0.chunk))) }
            .sorted { $0.score < $1.score }
        var cites = Set(hits.map(\.chunk.citation))
        for h in ranked where seen.insert(h.chunk.id).inserted && cites.insert(h.chunk.citation).inserted {
            hits.append(h)
        }
        return Array(hits.prefix(limit))
    }

    /// Down-weights rules few of this app's pilots fly under, so they surface only when nothing
    /// general matches: Part 91 Subpart K (fractional ownership, §§ 91.1001–91.1443) restates a
    /// great deal of Part 91 in nearly the same words. bm25 is negative-is-better, so the factor < 1.
    static func weight(_ c: ReferenceChunk) -> Double {
        if case .far(_, let section) = c.target, section.range(of: #"^91\.1\d{3}"#, options: .regularExpression) != nil {
            return 0.5
        }
        // Part 141 governs flight SCHOOLS; its appendices restate the part 61 hour requirements.
        if case .far(let part, _) = c.target, part == "14-141" { return 0.6 }
        return 1
    }

    func chunk(id: String) -> ReferenceChunk? {
        run("SELECT display, title, body, id, target, 0 FROM chunks WHERE id = ?", id).first?.chunk
    }

    // MARK: SQL plumbing

    private func run(_ sql: String, _ arg: String, limit: Int? = nil) -> [ReferenceHit] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, arg, -1, Self.SQLITE_TRANSIENT)
        if let limit { sqlite3_bind_int(st, 2, Int32(limit)) }
        var out: [ReferenceHit] = []
        while sqlite3_step(st) == SQLITE_ROW {
            func col(_ i: Int32) -> String { sqlite3_column_text(st, i).map { String(cString: $0) } ?? "" }
            guard let target = ReferenceTarget(encoded: col(4)) else { continue }
            let chunk = ReferenceChunk(id: col(3), citation: col(0), title: col(1), text: col(2), target: target)
            out.append(ReferenceHit(chunk: chunk, score: sqlite3_column_double(st, 5)))
        }
        return out
    }

    /// Citations are stored with their punctuation spelled out so the tokenizer keeps "91.155" and
    /// "6-4-2" as searchable units: "14 CFR 91.155(c)" → "14 CFR 91p155 (c)".
    static func searchable(_ citation: String) -> String {
        citation.replacingOccurrences(of: ".", with: "p").replacingOccurrences(of: "-", with: "h")
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let m = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw IndexError.sql(m)
        }
    }

    private static func scalar(_ db: OpaquePointer, _ sql: String) -> String? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW, let t = sqlite3_column_text(st, 0) else { return nil }
        return String(cString: t)
    }

    enum IndexError: Error { case open, sql(String) }
}

// MARK: - Query

/// Turns a pilot's question into an FTS5 expression: citations pulled out, words normalized,
/// filler dropped, aviation shorthand expanded ("lost comms" → "two-way radio communications failure").
struct ReferenceQuery {
    /// Citations named in the question: "91.185", "91.155(b)", "6-4-2".
    let citations: [String]
    /// Words and phrases to match, after expansion.
    let terms: [String]
    /// The question is about flight schools, so part 141 isn't held back (see `ReferenceIndex.weight`).
    let aboutSchools: Bool

    init(_ question: String) {
        var q = question.lowercased()
            .replacingOccurrences(of: #"[\x{2212}\x{2013}\x{2010}\x{2011}]"#, with: "-", options: .regularExpression)
            .replacingOccurrences(of: "’", with: "'")
        // Citations: "91.185", "§ 61.57(c)", "14 cfr 91.3", "aim 6-4-2", "6-4-2". A decimal whose part
        // is not in the catalog ("121.5", "29.92") is a frequency or a setting: a figure to search for.
        var cites: [String] = [], figures: [String] = []
        let citeRE = try! NSRegularExpression(pattern: #"\b(?:(\d{1,3})\.\d{1,4}[a-z]?|\d{1,2}-\d{1,2}-\d{1,3})\b(?:\s?(\([a-z]{1,2}\)))?"#)
        let ns = q as NSString
        for m in citeRE.matches(in: q, range: NSRange(location: 0, length: ns.length)).reversed() {
            let suffix = m.range(at: 2)
            let number = ns.substring(with: suffix.location == NSNotFound ? m.range
                                      : NSRange(location: m.range.location, length: suffix.location - m.range.location))
                .trimmingCharacters(in: .whitespaces)
            if m.range(at: 1).location != NSNotFound {
                guard let part = Int(ns.substring(with: m.range(at: 1))), CitationVerifier.indexedParts.contains(part) else {
                    figures.insert(number, at: 0)
                    continue
                }
                cites.insert(number + (suffix.location == NSNotFound ? "" : ns.substring(with: suffix)), at: 0)
            } else {
                cites.insert(number, at: 0)
            }
            q = (q as NSString).replacingCharacters(in: m.range, with: " ")
        }
        citations = cites

        var phrases: [String] = []
        for (pattern, expansions) in ReferenceSynonyms.table where q.range(of: pattern, options: .regularExpression) != nil {
            phrases += expansions
        }
        // "class b" → the FAR's own section title, "operations in class b airspace" — unless the question
        // is about something else IN that airspace (cloud clearance, speed), which has its own rule.
        if phrases.allSatisfy({ $0 == "airspace" }), let r = q.range(of: #"\bclass ([a-g])\b"#, options: .regularExpression) {
            let letter = q[r].suffix(1)
            phrases.insert(contentsOf: ["class \(letter) airspace", "operations in class \(letter) airspace"], at: 0)
        }
        for f in figures { q = q.replacingOccurrences(of: f, with: " ") }
        let words = q.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count > 1 && !ReferenceSynonyms.stopWords.contains($0) }
        var seen = Set<String>()
        terms = (figures + phrases + words).filter { seen.insert($0).inserted }
        aboutSchools = question.range(of: #"\b141\b|school"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// `"night" OR "fuel" OR "fuel requirements"` — every term quoted so user text can never be
    /// FTS5 syntax. nil when nothing searchable is left.
    var matchExpression: String? {
        guard !terms.isEmpty else { return nil }
        return terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "") + "\"" }.joined(separator: " OR ")
    }
}

/// The sentence of a passage that best matches the question — the instant answer, shown exactly as
/// published before any model runs. nil when no word of the question is in the passage.
enum ReferenceHighlight {
    static func best(in c: ReferenceChunk, for q: ReferenceQuery) -> String? {
        // Porter-like: compare on a stem, so "passengers" finds "passenger".
        func stem(_ w: String) -> String { w.count > 5 ? String(w.prefix(w.count - 2)) : w }
        let title = c.title.lowercased()
        let terms = q.terms.map { ($0.contains(" ") ? $0 : stem($0), Double($0.count)) }
        var best: (text: String, score: Double)?
        for s in AssistantPrompt.sentences(c.text) {
            let low = s.lowercased()
            // A word already in the title says nothing about WHICH sentence answers.
            let score = terms.reduce(0) { $0 + (low.contains($1.0) ? $1.1 * (title.contains($1.0) ? 0.3 : 1) : 0) }
            if score > (best?.score ?? 0) { best = (s, score) }
        }
        guard let text = best?.text else { return nil }
        // "(ii) If being radar vectored…" means nothing without the paragraph it hangs from: the nearest
        // "(a)", "(b)" above it — never another paragraph's opening ("(a) … airplane" over a rotorcraft item).
        let all = AssistantPrompt.sentences(c.text)
        func isParagraph(_ t: String) -> Bool { t.range(of: #"^\([a-hj-uwyz]\)"#, options: .regularExpression) != nil }
        if text.hasPrefix("("), !isParagraph(text), let at = all.firstIndex(of: text),
           let lead = all[..<at].lastIndex(where: isParagraph) {
            return all[lead] + (lead == at - 1 ? " " : " … ") + text
        }
        return text
    }
}

/// Pilot shorthand → the words the FAR/AIM actually use. Regex keys over the lowercased question.
enum ReferenceSynonyms {
    static let table: [(String, [String])] = [
        (#"los(e|t|ing|s) (of )?(my )?(com|radio)|nordo|no radio|radio(s)? (fail|died|dead|quit|went|(is|are)(n't| not) work)|(tower|atc|controller|approach).*(isn't|not|won't|doesn't) (answer|respond|reply)|comm(s|unications)? fail"#, ["two-way radio communications failure", "radio failure", "7600"]),
        (#"deviat.*emergenc|emergenc.*deviat|emergency authority"#, ["responsibility and authority of the pilot in command", "emergency"]),
        (#"(instruments?|equipment) (are )?required|required (instruments?|equipment)"#, ["instrument and equipment requirements"]),
        (#"restricted area|prohibited area"#, ["restricted and prohibited areas", "restricted areas"]),
        (#"decision alt|\bda\b|\bmda\b|descend below|minimum descent"#, ["takeoff and landing under ifr", "decision altitude", "minimum descent altitude"]),
        (#"\bils\b|localizer|glide ?slope"#, ["instrument landing system"]),
        (#"accident report|report.*accident.*due|statement.*accident|file a report"#, ["reports and statements to be filed"]),
        (#"student pilot"#, ["student pilot", "general limitations"]),
        (#"instrument rating"#, ["instrument rating requirements"]),
        (#"\b7600\b"#, ["two-way radio communications failure"]),
        (#"\b7700\b|mayday|declare (an )?emergency"#, ["emergency", "distress"]),
        (#"\b7500\b|hijack"#, ["unlawful interference"]),
        (#"pan[- ]?pan|urgency"#, ["urgency"]),
        (#"fuel (reserve|minimum|requirement)|how much (fuel|gas)|minimum fuel|reserve fuel|\bgas\b"#, ["fuel requirements", "fuel"]),
        (#"\bcurren(t|cy)\b|recency|recent experience|carry(ing)? (passengers|people)|(take ?offs?|landings?).*full stop|approaches in"#, ["recent flight experience", "pilot in command"]),
        (#"flight review|\bbfr\b"#, ["flight review"]),
        (#"\bipc\b|instrument proficiency|instrument current"#, ["instrument proficiency check", "instrument experience"]),
        (#"\bsvfr\b|special vfr"#, ["special vfr"]),
        (#"vfr (weather )?min|cloud clearance|(close|far|distance).*clouds?|basic vfr|visibility requirement"#, ["basic vfr weather minimums", "distance from clouds"]),
        (#"\bclass ([a-g])\b"#, ["airspace"]),
        (#"\btfr\b|temporary flight restriction"#, ["temporary flight restrictions"]),
        (#"\bmoa\b"#, ["military operations area"]),
        (#"oxygen|\bo2\b"#, ["supplemental oxygen", "oxygen"]),
        (#"alcohol|drink|\bbeers?\b|\bwine\b|hangover|bottle to throttle"#, ["alcohol or drugs"]),
        (#"right of way|who has priority|head[- ]on|converging|overtak"#, ["right-of-way rules"]),
        (#"minimum safe alt|how low|\bmsa\b|highest obstacle|over (a )?(town|city|house|people)"#, ["minimum safe altitudes"]),
        (#"cruising alt|altitude.*(heading|direction)|hemispheric|east ?bound|west ?bound|odd thousand|even thousand"#, ["vfr cruising altitude", "ifr cruising altitude"]),
        (#"speed limit|airspeed limit|max(imum)? (air)?speed|how fast|250 (knots|kts)|200 (knots|kts)"#, ["aircraft speed"]),
        (#"\bnight\b"#, ["night"]),
        (#"inop|inoperative|\bmel\b|\bbroken\b|burn(ed|t) out|(isn't|not) working"#, ["inoperative instruments and equipment"]),
        (#"annual|100[- ]hour|inspection"#, ["inspections"]),
        (#"\belt\b|locator"#, ["emergency locator transmitter"]),
        (#"transponder|mode c"#, ["atc transponder and altitude reporting equipment and use", "transponder"]),
        (#"ads-?b"#, ["ads-b out equipment and use", "ads-b out"]),
        (#"alternate"#, ["alternate airport", "ifr alternate"]),
        (#"\b(ifr )?fuel\b.*\bifr\b|\bifr\b.*\bfuel\b"#, ["fuel requirements for flight in ifr conditions"]),
        (#"accident|incident|ntsb|crash"#, ["immediate notification", "aircraft accident"]),
        (#"medical|basicmed|basic med"#, ["medical certificate", "basicmed"]),
        (#"logbook|log ?book|logging"#, ["pilot logbooks"]),
        (#"wake|vortex|vortices|(behind|after) a (heavy|large|big|jet)"#, ["wake turbulence"]),
        (#"light gun|light signal|(steady|flashing) (red|green|white)"#, ["traffic control light signals"]),
        (#"traffic pattern|downwind|base leg|crosswind leg"#, ["traffic patterns"]),
        (#"hold(ing)? (pattern|entr)|enter.* hold\b"#, ["holding"]),
        (#"\batis\b"#, ["automatic terminal information service"]),
        (#"\bic(e|ing)\b"#, ["icing"]),
        (#"thunderstorm|convective"#, ["thunderstorms"]),
        (#"density alt"#, ["density altitude"]),
        (#"altimeter setting|kollsman"#, ["altimeter settings"]),
        (#"intercept"#, ["interception procedures"]),
        (#"sterile"#, ["sterile cockpit"]),
        (#"seat ?belt|shoulder harness"#, ["safety belts"]),
        (#"drone|\buas\b|suas|part 107"#, ["small unmanned aircraft"]),
        (#"pireps?|pilot report"#, ["pilot weather reports"]),
        (#"(go|missed) around|missed approach"#, ["missed approach"]),
        (#"visual approach"#, ["visual approach"]),
        (#"contact approach"#, ["contact approach"]),
        (#"paperwork|what documents|\barrow\b|airworthiness certificate|registration"#, ["civil aircraft certifications required", "airworthiness certificate"]),
        (#"minimum ifr alt|ifr.*mountain|mountain.*ifr"#, ["minimum altitudes for ifr operations"]),
        (#"useful consciousness|hypoxi"#, ["effects of altitude", "hypoxia"]),
        (#"retractable|complex air|high[- ]performance|tail ?wheel|tail ?dragger"#, ["additional training", "complex airplanes", "type rating requirements"]),
        (#"(break|bust|ignore|violate).*(rule|reg)|goes? (badly )?wrong"#, ["responsibility and authority of the pilot in command", "emergency"]),
        (#"(nav|position|strobe|beacon|anti-?collision|landing) lights?"#, ["aircraft lights", "position lights"]),
        (#"(split|shar).*(cost|expense|fuel|bill)|pro rata|for hire|get paid|compensation"#, ["private pilot privileges and limitations", "pro rata share"]),
        (#"how many hours|hours (do|for|to)"#, ["aeronautical experience"]),
        (#"moved|(new|change).*address"#, ["change of address"]),
        (#"\bphone|ipad|tablet|laptop|electronic device"#, ["portable electronic devices"]),
        (#"clearance.*(accept|refuse|comply|follow)|(accept|refuse|decline).*clearance"#, ["compliance with atc clearances and instructions", "clearance"]),
        (#"taxi.*(across|cross)|cross.*runway"#, ["taxiing", "taxi across"]),
        (#"guard freq|\b121\.5\b"#, ["121.5", "emergency frequency"]),
        (#"helicopter"#, ["rotorcraft", "helicopter"]),
        (#"\bdme\b|\bvor\b check"#, ["vor receiver check"]),
    ]

    static let stopWords: Set<String> = [
        "a", "an", "the", "is", "are", "am", "be", "do", "does", "can", "could", "should", "would", "will",
        "i", "me", "my", "we", "you", "your", "it", "its", "of", "to", "in", "on", "at", "for", "with",
        "what", "whats", "when", "where", "which", "who", "how", "why", "if", "and", "or", "not", "no",
        "there", "this", "that", "these", "those", "have", "has", "had", "need", "required", "require",
        "rule", "rules", "regulation", "regulations", "far", "fars", "aim", "cfr", "say", "says", "about",
        "tell", "much", "many", "any", "some", "get", "go", "up", "as", "by", "from", "so", "than", "then",
        "allowed", "legal", "ok", "okay", "please", "must", "may", "know",
    ]
}
