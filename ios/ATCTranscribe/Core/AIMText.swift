import Foundation
import PDFKit

/// The AIM as text: the FAA's own HTML edition (`faa.gov/air_traffic/publications/atpubs/aim_html/`),
/// stored page by page with its figures, so it reads as reflowed text with real tables and diagrams,
/// and can be searched paragraph by paragraph.
///
/// WHY THE HTML AND NOT TEXT PULLED OUT OF THE PDF. The PDF is laid out for print: two-column
/// tables, figures as page art, running headers. Text extracted from it loses table structure and
/// figures entirely. The FAA publishes the same edition as DITA-generated HTML — every paragraph a
/// `<h4 class="paragraph-title" id="6-4-2">`, every table a `<table>` with its caption, every figure
/// an `<img>` — so the text view shows exactly what the FAA publishes, not a reconstruction.
///
/// THE TWO STAY IN STEP through the paragraph number. `AIMPageMap` finds each paragraph heading
/// ("6−4−2.") in the PDF's text, so the reader can switch from text to PDF, or back, at the same
/// paragraph.

// MARK: - Index

/// One paragraph: "6-4-2. Transponder Operation During Two-way Communications Failure".
struct AIMParagraph: Codable, Hashable, Sendable, Identifiable {
    /// "6-4-2" — the HTML anchor and the AIM's own paragraph number.
    let id: String
    let title: String
    /// Plain text of the paragraph's body, for search.
    let text: String
    /// The page file it lives in ("chap6_section_4.html").
    let file: String

    var label: String { "\(id). \(title)" }
}

/// One stored HTML page: a section of a chapter, or an appendix.
struct AIMTextPage: Codable, Hashable, Sendable, Identifiable {
    let file: String
    /// "Chapter 6. Emergency Procedures" (nil for an appendix).
    let chapter: String?
    /// "Section 4. Two-way Radio Communications Failure", or the appendix title.
    let title: String
    let paragraphs: [AIMParagraph]
    var id: String { file }
}

/// What is stored as `aim_html/index.json`.
struct AIMTextIndex: Codable, Sendable {
    /// "Change 3 · effective 7/9/2026", from the HTML edition's index page.
    let edition: String
    let pages: [AIMTextPage]
    let downloaded: Date
    /// Figures that could not be fetched. Shown, never hidden: a missing diagram is a missing rule.
    let missingFigures: Int
    /// `AIMHTML.parserVersion` that read the pages; nil for copies stored before versions existed.
    var parser: Int? = AIMHTML.parserVersion

    var isStale: Bool { (parser ?? 1) < AIMHTML.parserVersion }

    /// The same edition read again from its stored pages. nil unless every page is there and readable.
    func reparsed(from dir: URL) -> AIMTextIndex? {
        var fresh: [AIMTextPage] = []
        for p in pages {
            guard let html = try? String(contentsOf: dir.appendingPathComponent(p.file), encoding: .utf8),
                  let body = AIMHTML.storedBody(html) else { return nil }
            fresh.append(AIMHTML.page(file: p.file, body: body))
        }
        guard !fresh.isEmpty else { return nil }
        return AIMTextIndex(edition: edition, pages: fresh, downloaded: downloaded, missingFigures: missingFigures)
    }

    var paragraphs: [AIMParagraph] { pages.flatMap(\.paragraphs) }

    func paragraph(_ id: String) -> AIMParagraph? { paragraphs.first { $0.id == id } }
    func page(_ file: String) -> AIMTextPage? { pages.first { $0.file == file } }
}

// MARK: - HTML

/// Pulls what the app needs out of the FAA's AIM HTML. Regular-expression based on purpose: the
/// pages are machine-generated (DITA-OT) and regular, and a lenient extractor that keeps going
/// past an oddity is the right failure mode for a reference — an HTML parser that rejects a page
/// would lose the page.
enum AIMHTML {
    /// Raise when a fix changes what `page` returns, so stored copies are read again.
    /// 2: headings the FAA marks as revised (`data-rev`) are paragraphs too.
    static let parserVersion = 2

    static let base = URL(string: "https://www.faa.gov/air_traffic/publications/atpubs/aim_html/")!
    static var indexURL: URL { base.appendingPathComponent("index.html") }

    /// Section and appendix pages in reading order: chapter 0…11 by section, then appendices.
    /// (The index page lists appendices FIRST, in its sidebar; that is navigation, not order.)
    static func pageFiles(inIndex html: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #"href="\./((?:chap\d+_section_\d+|appendix_\d+)\.html)""#)
        var seen = Set<String>()
        let files = matches(re, html).compactMap { m -> String? in
            let f = m[1]; return seen.insert(f).inserted ? f : nil
        }
        return files.sorted { sortKey($0) < sortKey($1) }
    }

    private static func sortKey(_ f: String) -> (Int, Int, Int) {
        let nums = f.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        if f.hasPrefix("appendix") { return (1, nums.first ?? 0, 0) }
        return (0, nums.first ?? 0, nums.dropFirst().first ?? 0)
    }

    /// "Change 3 · effective 7/9/2026".
    static func edition(inIndex html: String) -> String {
        func field(_ name: String) -> String? {
            let re = try! NSRegularExpression(pattern: "<strong>\(name):</strong>\\s*([^<]+)<")
            return matches(re, html).first.map { $0[1].trimmingCharacters(in: .whitespaces) }
        }
        let parts = [field("Change"), field("Effective").map { "effective \($0)" }].compactMap { $0 }
        return parts.isEmpty ? "Current edition" : parts.joined(separator: " · ")
    }

    /// The content of one page — everything inside `<main>`, with scripts removed.
    static func mainContent(_ html: String) -> String? {
        guard let start = html.range(of: "<main"), let open = html[start.upperBound...].range(of: ">"),
              let end = html.range(of: "</main>", range: open.upperBound..<html.endIndex) else { return nil }
        var body = String(html[open.upperBound..<end.lowerBound])
        body = body.replacingOccurrences(of: #"<script\b[^>]*>[\s\S]*?</script>"#, with: "", options: .regularExpression)
        return body
    }

    /// Relative figure paths the page uses ("images/aim0403_AutoC.png").
    static func images(in body: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #"src="\./(images/[^"]+)""#)
        return Array(Set(matches(re, body).map { $0[1] })).sorted()
    }

    /// Chapter/section titles and the paragraphs of one page.
    static func page(file: String, body: String) -> AIMTextPage {
        let chapter = firstText(#"<h1\b[^>]*\sclass="chapter-title[^"]*"[^>]*>([\s\S]*?)</h1>"#, body)
        let section = firstText(#"<h2\b[^>]*\sclass="section-title[^"]*"[^>]*>([\s\S]*?)</h2>"#, body)
            ?? firstText(#"<h1\b[^>]*\sclass="title topictitle1[^"]*"[^>]*>([\s\S]*?)</h1>"#, body)
            ?? file
        // Other attributes come and go: a revised paragraph is `<h4 class="…" data-rev="basic" id="5-4-9">`.
        let re = try! NSRegularExpression(pattern: #"<h4\b(?=[^>]*\sclass="paragraph-title[ "])[^>]*\sid="([^"]+)"[^>]*>([\s\S]*?)</h4>"#)
        let ns = body as NSString
        let hits = re.matches(in: body, range: NSRange(location: 0, length: ns.length))
        var paras: [AIMParagraph] = []
        for (i, m) in hits.enumerated() {
            let id = ns.substring(with: m.range(at: 1))
            var title = plain(ns.substring(with: m.range(at: 2)))
            // "6-4-2. Transponder Operation…" → "Transponder Operation…"
            if title.hasPrefix(id) { title = String(title.dropFirst(id.count)).trimmingCharacters(in: CharacterSet(charactersIn: ". ")) }
            let from = m.range.location + m.range.length
            let to = i + 1 < hits.count ? hits[i + 1].range.location : ns.length
            let text = plain(ns.substring(with: NSRange(location: from, length: to - from)))
            paras.append(AIMParagraph(id: id, title: title, text: text, file: file))
        }
        return AIMTextPage(file: file, chapter: chapter.map(plain), title: plain(section), paragraphs: paras)
    }

    /// A stored page: the FAA's content, a viewport, and previous/next links. Styling is injected
    /// by the reader at display time, so a theme change never needs a re-download.
    static func storedPage(body: String, previous: AIMTextPage?, next: AIMTextPage?) -> String {
        func link(_ p: AIMTextPage?, _ arrow: String, _ cls: String) -> String {
            guard let p else { return "<span></span>" }
            let label = escape(p.title)
            return #"<a class="\#(cls)" href="\#(p.file)">\#(arrow == "‹" ? "‹ " : "")\#(label)\#(arrow == "›" ? " ›" : "")</a>"#
        }
        return """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1"></head>
        <body class="aim">\(body)
        <nav class="pager">\(link(previous, "‹", "prev"))\(link(next, "›", "next"))</nav>
        </body></html>
        """
    }

    /// The FAA's content back out of a `storedPage`.
    static func storedBody(_ html: String) -> String? {
        guard let start = html.range(of: #"<body class="aim">"#),
              let end = html.range(of: #"<nav class="pager">"#, options: .backwards),
              start.upperBound <= end.lowerBound else { return nil }
        return String(html[start.upperBound..<end.lowerBound])
    }

    // MARK: text helpers

    /// Tags stripped, entities decoded, whitespace collapsed.
    static func plain(_ html: String) -> String {
        let noTags = html.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return CFRParser.collapse(decodeEntities(noTags))
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = s
        for (k, v) in ["&nbsp;": " ", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"] {
            out = out.replacingOccurrences(of: k, with: v)
        }
        let re = try! NSRegularExpression(pattern: #"&#(x?)([0-9A-Fa-f]+);"#)
        let ns = out as NSString
        var result = ""
        var last = 0
        for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let hex = ns.substring(with: m.range(at: 1)) == "x"
            if let v = UInt32(ns.substring(with: m.range(at: 2)), radix: hex ? 16 : 10), let u = Unicode.Scalar(v) {
                result.unicodeScalars.append(u)
            }
            last = m.range.location + m.range.length
        }
        result += ns.substring(from: last)
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func firstText(_ pattern: String, _ s: String) -> String? {
        let re = try! NSRegularExpression(pattern: pattern)
        return matches(re, s).first?[1]
    }

    private static func matches(_ re: NSRegularExpression, _ s: String) -> [[String]] {
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
        }
    }
}

// MARK: - Text ↔ PDF

/// Where each AIM paragraph heading sits in the PDF: page index and the heading's top, in page
/// coordinates (PDF space: y grows UP the page).
struct AIMPageMap: Codable, Sendable {
    struct Spot: Codable, Hashable, Sendable { let id: String; let page: Int; let y: Double }
    /// In document order — page ascending, then top-to-bottom (y descending).
    let spots: [Spot]

    func spot(_ id: String) -> Spot? { spots.first { $0.id == id } }

    /// The paragraph being read at a PDF position: the last heading at or above the top of the
    /// view. A heading a few points below the top still counts — it is what the eye lands on.
    func paragraph(atPage page: Int, top y: Double) -> String? {
        spots.last { $0.page < page || ($0.page == page && $0.y >= y - 24) }?.id
            ?? spots.first?.id
    }

    /// Builds the map by reading every page's text once.
    ///
    /// TABLE OF CONTENTS PAGES list every paragraph too ("6−4−2. Transponder Operation… 6−4−2"), so
    /// a heading only counts from its own section's first page onward — which the PDF's outline
    /// gives ("Chapter 6 › Section 4" → page 511). Paragraph numbers in the PDF use U+2212 MINUS SIGN
    /// or dashes, not hyphens; all are accepted.
    static func build(_ doc: PDFDocument) -> AIMPageMap {
        let sectionStart = sectionStarts(doc)
        let firstBody = sectionStart.values.min() ?? 0
        let re = try! NSRegularExpression(
            pattern: #"(?m)^[ \t]*(\d{1,2})[\x{2212}\x{2013}\x{2010}\x{2011}\-](\d{1,2})[\x{2212}\x{2013}\x{2010}\x{2011}\-](\d{1,3})\.\s"#)
        var seen = Set<String>()
        var spots: [Spot] = []
        for i in firstBody..<doc.pageCount {
            guard let page = doc.page(at: i), let text = page.string else { continue }
            let ns = text as NSString
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let c = ns.substring(with: m.range(at: 1)), s = ns.substring(with: m.range(at: 2))
                let id = "\(c)-\(s)-\(ns.substring(with: m.range(at: 3)))"
                if let start = sectionStart["\(c)-\(s)"], i < start { continue }
                guard !seen.contains(id) else { continue }
                let sel = page.selection(for: NSRange(location: m.range(at: 1).location,
                                                      length: m.range(at: 3).location + m.range(at: 3).length - m.range(at: 1).location))
                let y = sel.map { Double($0.bounds(for: page).maxY) } ?? Double(page.bounds(for: .mediaBox).maxY)
                seen.insert(id)
                spots.append(Spot(id: id, page: i, y: y))
            }
        }
        spots.sort { $0.page != $1.page ? $0.page < $1.page : $0.y > $1.y }
        return AIMPageMap(spots: spots)
    }

    /// "6-4" → first page of Chapter 6 Section 4, from the PDF outline.
    static func sectionStarts(_ doc: PDFDocument) -> [String: Int] {
        guard let root = doc.outlineRoot else { return [:] }
        var out: [String: Int] = [:]
        let chapRE = try! NSRegularExpression(pattern: #"^Chapter (\d+)\."#)
        let secRE = try! NSRegularExpression(pattern: #"^Section (\d+)\."#)
        func num(_ re: NSRegularExpression, _ s: String) -> String? {
            let ns = s as NSString
            return re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        }
        for i in 0..<root.numberOfChildren {
            guard let ch = root.child(at: i), let c = num(chapRE, ch.label ?? "") else { continue }
            for j in 0..<ch.numberOfChildren {
                guard let sec = ch.child(at: j), let s = num(secRE, sec.label ?? ""),
                      let p = sec.destination?.page else { continue }
                out["\(c)-\(s)"] = doc.index(for: p)
            }
        }
        return out
    }
}

// MARK: - Search

/// What was typed in a library search box, ready to compare with FAR and AIM text: citation
/// prefixes dropped ("14 CFR 91.155", "FAR 91.155(b)", "section 91.155" → "91.155"; "Section 4"
/// is a heading, so it stays), and any dash,
/// apostrophe or space matching any other (the FAA writes "Two‐way" with U+2010).
struct LibraryQuery: Sendable {
    let text: String
    private let literal: NSRegularExpression?
    /// Used when nothing contains the query as typed.
    private let words: [NSRegularExpression]

    init(_ typed: String) {
        var t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[\x{2212}\x{2010}-\x{2013}]"#, with: "-", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?i)^(?:(?:(?:14|49)\s*)?(?:cfr|fars?|aim)\b\s*)?(?:§+\s*|sections?\s+(?=\d+[.\-]\d))?(?=\d)"#,
                                   with: "", options: .regularExpression)
        if let r = t.range(of: #"^\d+\.\d+[a-z]?(?=\s*\([A-Za-z0-9]{1,5}\)[()A-Za-z0-9 ]*$)"#, options: .regularExpression) { t = String(t[r]) }
        text = t
        literal = t.isEmpty ? nil : Self.regex(t, wordStart: false)
        // "two-way" is two words; "6-4-2" is one.
        let all = t.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .flatMap { w in w.contains(where: \.isNumber) ? [String(w)] : w.split(separator: "-").map(String.init) }
        let telling = all.filter { !ReferenceSynonyms.stopWords.contains($0) }
        words = all.count < 2 || telling.isEmpty ? [] : telling.compactMap { Self.regex($0, wordStart: true) }
    }

    private static func regex(_ s: String, wordStart: Bool) -> NSRegularExpression? {
        let body = s.map { c -> String in
            switch c {
            case "-": return #"[\-\x{2212}\x{2010}-\x{2013}]"#
            case "'", "’": return "['’]"
            case _ where c.isWhitespace: return #"\s"#
            default: return NSRegularExpression.escapedPattern(for: String(c))
            }
        }.joined()
        return try? NSRegularExpression(pattern: (wordStart ? #"(?<![\p{L}\p{N}])"# : "") + body, options: .caseInsensitive)
    }

    private static func first(_ re: NSRegularExpression, _ s: String) -> Range<String.Index>? {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)).flatMap { Range($0.range, in: s) }
    }

    /// Where `s` contains the query as typed.
    func range(in s: String) -> Range<String.Index>? { literal.flatMap { Self.first($0, s) } }

    /// The passage of `texts` holding the most of the query's words, when every word is in one of
    /// them. The range is the most telling word: a number, else the longest.
    func wordMatch(in texts: [String]) -> (text: Int, range: Range<String.Index>)? {
        guard !words.isEmpty else { return nil }
        var best: (text: Int, count: Int, range: Range<String.Index>)?
        var found = Set<Int>()
        for (i, s) in texts.enumerated() {
            let hits = words.enumerated().compactMap { n, re in Self.first(re, s).map { (n, $0) } }
            found.formUnion(hits.map(\.0))
            guard hits.count > best?.count ?? 0 else { continue }
            let telling = hits.map(\.1).max { a, b in
                let x = s[a], y = s[b]
                let nx = x.first?.isNumber ?? false, ny = y.first?.isNumber ?? false
                return nx != ny ? ny : x.count < y.count
            }
            best = telling.map { (i, hits.count, $0) }
        }
        guard found.count == words.count, let b = best else { return nil }
        return (b.text, b.range)
    }

    static func snippet(_ s: String, _ r: Range<String.Index>) -> String {
        let start = s.index(r.lowerBound, offsetBy: -60, limitedBy: s.startIndex) ?? s.startIndex
        let end = s.index(r.upperBound, offsetBy: 120, limitedBy: s.endIndex) ?? s.endIndex
        return (start > s.startIndex ? "…" : "") + s[start..<end] + (end < s.endIndex ? "…" : "")
    }
}

/// FAR sections by number and title first (typing "91.155" should land on 91.155, not on every
/// paragraph that cites it), then body text, then sections holding every word typed.
enum CFRSearch {
    struct Hit: Sendable {
        let index: Int
        /// nil for a number or title match.
        let snippet: String?
        /// The matched text as published, for the reader to mark.
        let mark: String?
    }

    static func search(_ q: LibraryQuery, in sections: [CFRSection], limit: Int = 60) -> [Hit] {
        var heads: [Hit] = [], bodies: [Hit] = []
        for (i, s) in sections.enumerated() {
            if s.matches(q) {
                heads.append(Hit(index: i, snippet: nil, mark: q.range(in: s.title).map { String(s.title[$0]) } ?? q.text))
            } else if bodies.count < limit, let p = s.bodyMatch(q), let h = body(i, p, q.range(in: CFRSection.plain(p))) {
                bodies.append(h)
            }
        }
        if heads.isEmpty && bodies.isEmpty {
            for (i, s) in sections.enumerated() where bodies.count < limit {
                let texts = [s.title] + s.paragraphs.map(CFRSection.plain)
                if let m = q.wordMatch(in: texts), let h = body(i, texts[m.text], m.range) { bodies.append(h) }
            }
        }
        return Array(heads.prefix(limit)) + bodies
    }

    /// What the reader should mark in a section the query found: the text as published, else as typed.
    static func mark(_ q: LibraryQuery, in s: CFRSection) -> String? {
        guard !q.text.isEmpty else { return nil }
        if let r = q.range(in: s.title) { return String(s.title[r]) }
        for p in s.paragraphs.lazy.map(CFRSection.plain) {
            if let r = q.range(in: p) { return String(p[r]) }
        }
        return q.text
    }

    private static func body(_ i: Int, _ paragraph: String, _ r: Range<String.Index>?) -> Hit? {
        let p = CFRSection.plain(paragraph)
        guard let r else { return Hit(index: i, snippet: p, mark: nil) }
        return Hit(index: i, snippet: LibraryQuery.snippet(p, r), mark: String(p[r]))
    }
}

enum AIMTextSearch {
    struct Hit: Identifiable, Hashable, Sendable {
        let paragraph: AIMParagraph
        /// nil for a heading match.
        let snippet: String?
        /// The matched text as published, for the reader to mark.
        var mark: String? = nil
        var id: String { paragraph.id }
    }

    /// Paragraph number or title first ("6-4-2", "transponder"), then body text, then paragraphs
    /// holding every word typed.
    static func search(_ typed: String, in index: AIMTextIndex, limit: Int = 60) -> [Hit] {
        let q = LibraryQuery(typed)
        guard !q.text.isEmpty else { return [] }
        let all = index.paragraphs
        var heads: [Hit] = [], bodies: [Hit] = []
        for p in all {
            if p.id == q.text || p.id.hasPrefix(q.text + "-") {
                heads.append(Hit(paragraph: p, snippet: nil))
            } else if let r = q.range(in: p.title) {
                heads.append(Hit(paragraph: p, snippet: nil, mark: String(p.title[r])))
            } else if bodies.count < limit, let r = q.range(in: p.text) {
                bodies.append(Hit(paragraph: p, snippet: LibraryQuery.snippet(p.text, r), mark: String(p.text[r])))
            }
        }
        if heads.isEmpty && bodies.isEmpty {
            for p in all where bodies.count < limit {
                guard let m = q.wordMatch(in: [p.text, p.title]) else { continue }
                let t = m.text == 0 ? p.text : p.title
                bodies.append(Hit(paragraph: p, snippet: LibraryQuery.snippet(t, m.range), mark: String(t[m.range])))
            }
        }
        return Array(heads.prefix(limit)) + bodies
    }
}
