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
        let chapter = firstText(#"<h1 class="chapter-title[^"]*">([\s\S]*?)</h1>"#, body)
        let section = firstText(#"<h2 class="section-title[^"]*">([\s\S]*?)</h2>"#, body)
            ?? firstText(#"<h1 class="title topictitle1"[^>]*>([\s\S]*?)</h1>"#, body)
            ?? file
        let re = try! NSRegularExpression(pattern: #"<h4 class="paragraph-title" id="([^"]+)">([\s\S]*?)</h4>"#)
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

enum AIMTextSearch {
    struct Hit: Identifiable, Hashable, Sendable {
        let paragraph: AIMParagraph
        /// nil for a heading match.
        let snippet: String?
        var id: String { paragraph.id }
    }

    /// Paragraph number or title first ("6-4-2", "transponder"), then body text.
    static func search(_ q: String, in index: AIMTextIndex, limit: Int = 60) -> [Hit] {
        let normalized = q.replacingOccurrences(of: #"[\x{2212}\x{2013}\x{2010}]"#, with: "-", options: .regularExpression)
        var heads: [Hit] = [], bodies: [Hit] = []
        for p in index.paragraphs {
            if p.id == normalized || p.id.hasPrefix(normalized + "-") || p.title.localizedCaseInsensitiveContains(q) {
                heads.append(Hit(paragraph: p, snippet: nil))
            } else if bodies.count < limit, let r = p.text.range(of: q, options: .caseInsensitive) {
                let start = p.text.index(r.lowerBound, offsetBy: -60, limitedBy: p.text.startIndex) ?? p.text.startIndex
                let end = p.text.index(r.upperBound, offsetBy: 120, limitedBy: p.text.endIndex) ?? p.text.endIndex
                bodies.append(Hit(paragraph: p, snippet: (start > p.text.startIndex ? "…" : "") + p.text[start..<end] + (end < p.text.endIndex ? "…" : "")))
            }
        }
        return Array(heads.prefix(limit)) + bodies
    }
}
