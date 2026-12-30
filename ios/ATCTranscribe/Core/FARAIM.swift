import Foundation
import PDFKit

/// The FAR/AIM, fetched from the two government sources the printed book is compiled from, so the
/// copy on the device is whatever is current at the source rather than whatever edition a publisher
/// last printed.
///
/// - **AIM**: the FAA's consolidated PDF (basic edition with every change folded in), from
///   `faa.gov/air_traffic/publications`. Its file name changes with each change ("…_chg1_chg2_and_chg3_
///   dtd_7_9_26…"), so the link is DISCOVERED by reading the publications page, never hard-coded:
///   superseded files stay on the FAA's server, so an old link would quietly install an old AIM.
///   The PDF carries a full bookmark outline (chapter › section › paragraph), which the reader uses
///   as its contents.
/// - **FARs**: the eCFR API (`ecfr.gov`), the official, daily-updated Code of Federal Regulations.
///   Each part is fetched as structured XML and parsed into sections once, so the reader can list,
///   search and display them natively and offline.
///
/// Both are public-domain US Government works, so this is free on every tier — the same reasoning
/// `Entitlements` gives for plate PDFs: charging for a byte we never serve.
///
/// NOT AN OFFICIAL SOURCE. The app shows exactly what the FAA and the eCFR publish, with the date
/// each was current, and says so on screen.

// MARK: - Catalog

/// One regulation part a pilot can download.
struct RegulationPart: Identifiable, Hashable, Codable, Sendable {
    /// CFR title: 14 (Aeronautics and Space) or 49 (Transportation — NTSB Part 830).
    let title: Int
    let part: String
    let name: String
    /// In the recommended set a new install offers to download in one tap.
    let recommended: Bool

    var id: String { "\(title)-\(part)" }
    /// "14 CFR Part 91".
    var citation: String { "\(title) CFR Part \(part)" }
    /// What pilots call it: "Part 91", or "NTSB 830" for the one that is not a FAR.
    var shortLabel: String { title == 49 ? "NTSB \(part)" : "Part \(part)" }
    /// eCFR's reader page for the part — "View on eCFR".
    var webURL: URL { URL(string: "https://www.ecfr.gov/current/title-\(title)/part-\(part)")! }

    func webURL(section: String) -> URL {
        URL(string: "https://www.ecfr.gov/current/title-\(title)/section-\(section)")!
    }

    /// The parts the FAR/AIM book carries that matter to the pilots this app serves, in book order.
    static let catalog: [RegulationPart] = [
        .init(title: 14, part: "1", name: "Definitions and Abbreviations", recommended: true),
        .init(title: 14, part: "43", name: "Maintenance, Preventive Maintenance, Rebuilding, and Alteration", recommended: false),
        .init(title: 14, part: "61", name: "Certification: Pilots, Flight Instructors, and Ground Instructors", recommended: true),
        .init(title: 14, part: "67", name: "Medical Standards and Certification", recommended: false),
        .init(title: 14, part: "68", name: "Requirements for Operating Certain Small Aircraft Without a Medical Certificate", recommended: false),
        .init(title: 14, part: "71", name: "Designation of Class A, B, C, D, and E Airspace Areas; Air Traffic Service Routes; and Reporting Points", recommended: false),
        .init(title: 14, part: "73", name: "Special Use Airspace", recommended: false),
        .init(title: 14, part: "91", name: "General Operating and Flight Rules", recommended: true),
        .init(title: 14, part: "97", name: "Standard Instrument Procedures", recommended: false),
        .init(title: 14, part: "103", name: "Ultralight Vehicles", recommended: false),
        .init(title: 14, part: "107", name: "Small Unmanned Aircraft Systems", recommended: false),
        .init(title: 14, part: "117", name: "Flight and Duty Limitations and Rest Requirements: Flightcrew Members", recommended: false),
        .init(title: 14, part: "119", name: "Certification: Air Carriers and Commercial Operators", recommended: false),
        .init(title: 14, part: "135", name: "Operating Requirements: Commuter and On Demand Operations", recommended: false),
        .init(title: 14, part: "137", name: "Agricultural Aircraft Operations", recommended: false),
        .init(title: 14, part: "141", name: "Pilot Schools", recommended: true),
        .init(title: 49, part: "830", name: "Notification and Reporting of Aircraft Accidents or Incidents and Overdue Aircraft", recommended: true),
    ]
}

// MARK: - Parsed regulations

/// One section of a part — "§ 91.103 Preflight action." and its paragraphs.
struct CFRSection: Identifiable, Hashable, Codable, Sendable {
    /// "91.103", or "Appendix A to Part 91" for an appendix.
    let number: String
    /// "Preflight action."
    let title: String
    /// Subpart letter ("B"), nil for a part with no subparts.
    let subpart: String?
    let paragraphs: [String]
    /// The section as HTML — tables with their spanning cells, emphasis, notes, figures — for the
    /// reader. Optional so a part stored before this existed still decodes (it falls back to text).
    var html: String? = nil
    var id: String { number }

    /// Joins the cells of a table row. See `CFRParser`.
    static let cellSeparator = "\t"
    static func isTableRow(_ p: String) -> Bool { p.contains(cellSeparator) }
    static func cells(_ p: String) -> [String] { p.components(separatedBy: cellSeparator) }
    /// A row as plain text, for sharing and search snippets.
    static func plain(_ p: String) -> String { cells(p).filter { !$0.isEmpty }.joined(separator: " | ") }

    /// Appendices and SFARs are named, not numbered ("Appendix A to Part 91", "Special Federal
    /// Aviation Regulation No. 50-2").
    var isAppendix: Bool { !(number.first?.isNumber ?? false) }
    /// "§ 91.103" or the appendix name, for headings and search results.
    var label: String { isAppendix ? number : "§ \(number)" }

    func matches(_ q: LibraryQuery) -> Bool {
        number.localizedCaseInsensitiveContains(q.text) || q.range(in: title) != nil
    }
    func bodyMatch(_ q: LibraryQuery) -> String? { paragraphs.first { q.range(in: $0) != nil } }
    func matches(_ q: String) -> Bool { matches(LibraryQuery(q)) }
    func bodyMatch(_ q: String) -> String? { bodyMatch(LibraryQuery(q)) }
}

/// A downloaded part, as stored on disk.
struct CFRDocument: Codable, Sendable {
    let part: RegulationPart
    /// "PART 91—GENERAL OPERATING AND FLIGHT RULES"
    let heading: String
    /// Subpart letter → "Subpart B—Flight Rules", in document order.
    let subparts: [Subpart]
    let sections: [CFRSection]
    /// The eCFR "up to date as of" date the text was fetched at (yyyy-MM-dd).
    let asOf: String
    /// The part's latest amendment date (yyyy-MM-dd) — what an update check compares.
    let amendedOn: String
    let downloaded: Date
    /// `CFRParser.version` that read it; nil for copies stored before versions existed.
    var parser: Int? = CFRParser.version

    /// Read by an older parser. The XML is not kept, so only a new download corrects it.
    var isStale: Bool { (parser ?? 1) < CFRParser.version }
    /// Shown wherever the text of a stale part is.
    static let staleNote = "Stored by an older version of the app. Fractions, line breaks in tables and indenting can be wrong. Install the update to correct them."

    /// A section as plain text for the share sheet, with the warning when the copy is stale.
    func sharedText(_ s: CFRSection) -> String {
        (["\(part.title) CFR \(s.label) \(s.title)"] + (isStale ? ["Note: " + Self.staleNote] : []) + s.paragraphs.map(CFRSection.plain))
            .joined(separator: "\n\n")
    }

    struct Subpart: Codable, Hashable, Sendable { let letter: String; let title: String }
}

/// Parses eCFR versioner XML (`/api/versioner/v1/full/{date}/title-N.xml?part=P`) into sections.
///
/// The shape that matters: `DIV5 TYPE=PART` › `DIV6 TYPE=SUBPART` › (`DIV7 TYPE=SUBJGRP` ›)
/// `DIV8 TYPE=SECTION` › `HEAD` + `P`/`FP`… ; appendices are `DIV9 TYPE=APPENDIX`. Amendment
/// history (`CITA`), authority and source notes are dropped — they are the citation trail, not the
/// rule. Tables are flattened to one paragraph per row with cells joined by a TAB
/// (`CFRSection.cellSeparator`) — a character `collapse` guarantees never occurs in ordinary text, so
/// the reader can tell a table row from prose and lay rows out as a grid.
final class CFRParser: NSObject, XMLParserDelegate {
    /// Raise when a fix changes what is stored, so older copies are marked for a new download.
    /// 2: paragraph (i) after a numbered (h), superscripts and fractions, line breaks in tables.
    static let version = 2

    struct Result {
        var heading = ""; var subparts: [CFRDocument.Subpart] = []; var sections: [CFRSection] = []
        /// eCFR figure paths the sections reference ("/graphics/er21fe14.021.gif").
        var graphics: [String] = []
    }

    static func parse(_ data: Data) -> Result? {
        let p = CFRParser()
        let x = XMLParser(data: data)
        x.delegate = p
        guard x.parse() else { return nil }
        return p.result
    }

    private var result = Result()
    private var subpart: String?
    private var awaitingSubpartHead = false
    private var awaitingPartHead = false
    // The section/appendix being read.
    private var secNumber: String?
    private var secTitle = ""
    private var secParas: [String] = []
    private var secIsAppendix = false
    // Text capture.
    private var buf: String?
    private var captureDepth = 0
    private var skipDepth = 0
    private var row: [String]?
    // HTML for the section being read.
    private var html = ""
    private var pTexts: [String] = []
    private var tableDepth = 0
    private var inTitleHead = false
    private var openTags: [String?] = []     // closing tag per XML element, nil = none
    private static let levelMark = "\u{1}"

    private static let skipped: Set<String> = ["CITA", "SECAUTH", "AUTH", "SOURCE", "APPRO"]
    private static let textBlocks: Set<String> = ["P", "FP", "HD1", "HD2", "HD3", "TD", "TH"]

    func parser(_ parser: XMLParser, didStartElement el: String, namespaceURI: String?,
                qualifiedName: String?, attributes a: [String: String]) {
        if skipDepth > 0 || Self.skipped.contains(el) { skipDepth += 1; return }
        openTags.append(secNumber != nil && !inTitleHead ? openHTML(el, a) : nil)
        switch el {
        case "DIV5":
            if a["TYPE"] == "PART" { awaitingPartHead = true }
        case "DIV6" where a["TYPE"] == "SUBPART":
            subpart = a["N"]; awaitingSubpartHead = true
        case "DIV8" where a["TYPE"] == "SECTION", "DIV9" where a["TYPE"] == "APPENDIX":
            secNumber = a["N"] ?? ""; secTitle = ""; secParas = []; secIsAppendix = el == "DIV9"
            html = ""; pTexts = []; tableDepth = 0
            openTags[openTags.count - 1] = nil
        case "HEAD":
            if secNumber != nil, secTitle.isEmpty {
                inTitleHead = true
                if let last = openTags.last, last != nil { html.removeLast(4); openTags[openTags.count - 1] = nil }  // drop the "<h5>"
            }
            beginCapture()
        case "TR":
            row = []
        case "br", "BR":
            buf?.append(" ")
        case "sup", "SUP", "SU":
            // "1<sup>1</sup>⁄4" is one and a quarter: without the space the plain text reads 11⁄4.
            if let c = buf?.last, c.isNumber || c == "%" { buf?.append(" ") }
        default:
            if Self.textBlocks.contains(el) { beginCapture() }
        }
    }

    func parser(_ parser: XMLParser, didEndElement el: String, namespaceURI: String?, qualifiedName: String?) {
        if skipDepth > 0 { skipDepth -= 1; return }
        if let close = openTags.popLast() ?? nil, secNumber != nil { html += close }
        if el == "TABLE" { tableDepth = max(0, tableDepth - 1) }
        switch el {
        case "HEAD":
            if inTitleHead { inTitleHead = false }
            let t = endCapture()
            if awaitingPartHead { result.heading = t; awaitingPartHead = false }
            else if awaitingSubpartHead, let s = subpart {
                result.subparts.append(.init(letter: s, title: t)); awaitingSubpartHead = false
            } else if secNumber != nil, secTitle.isEmpty {
                secTitle = t
            }
        case "DIV8", "DIV9":
            guard let n = secNumber else { return }
            finishSection(n)
        case "TR":
            if let r = row, !r.isEmpty, secNumber != nil { secParas.append(r.joined(separator: CFRSection.cellSeparator)) }
            row = nil
        case "TD", "TH":
            let t = endCapture()
            row?.append(t)
        default:
            if Self.textBlocks.contains(el) {
                let t = endCapture()
                if !t.isEmpty, secNumber != nil, captureDepth == 0 { secParas.append(t) }
                if el == "P", tableDepth == 0, secNumber != nil { pTexts.append(t) }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters s: String) {
        guard skipDepth == 0 else { return }
        buf?.append(s)
        if secNumber != nil, !inTitleHead { html += AIMHTML.escape(s) }
    }

    /// The HTML opened for an XML element, returning what closes it.
    private func openHTML(_ el: String, _ a: [String: String]) -> String? {
        func attr(_ k: String) -> String? { a.first { $0.key.lowercased() == k }?.value }
        func spans() -> String {
            ["colspan", "rowspan"].compactMap { k in attr(k).map { " \(k)=\"\($0)\"" } }.joined()
        }
        switch el {
        case "P":
            if tableDepth > 0 { html += "<p>"; return "</p>" }
            html += "<p class=\"\(Self.levelMark)\">"; return "</p>"
        case "FP", "PSPACE": html += "<p class=\"fp\">"; return "</p>"
        case "HD1", "HD2", "HD3", "HEAD": html += "<h5>"; return "</h5>"
        case "HED": html += "<b>"; return "</b> "
        case "I": html += "<i>"; return "</i>"
        case "SU", "sup", "SUP": html += "<sup>"; return "</sup>"
        case "sub", "SUB": html += "<sub>"; return "</sub>"
        case "br", "BR": html += "<br>"; return nil
        case "E":
            switch a["T"] ?? "" {
            case "02", "7462": html += "<b>"; return "</b>"
            case "51", "52", "54": html += "<sub>"; return "</sub>"
            case "53": html += "<sup>"; return "</sup>"
            default: html += "<i>"; return "</i>"
            }
        case "NOTE", "EDNOTE", "EFFDNOT": html += "<div class=\"note\">"; return "</div>"
        case "EXTRACT": html += "<blockquote>"; return "</blockquote>"
        case "TABLE": tableDepth += 1; html += "<div class=\"table-scroll-box\"><table>"; return "</table></div>"
        case "THEAD", "TBODY", "TR": let t = el.lowercased(); html += "<\(t)>"; return "</\(t)>"
        case "TH", "TD": let t = el.lowercased(); html += "<\(t)\(spans())>"; return "</\(t)>"
        case "img", "IMG":
            if let src = attr("src") {
                let name = (src as NSString).lastPathComponent
                if !result.graphics.contains(src) { result.graphics.append(src) }
                html += "<figure><img src=\"cfr-graphics/\(AIMHTML.escape(name))\" alt=\"Figure\"></figure>"
            }
            return nil
        default: return nil
        }
    }

    private func beginCapture() {
        if buf == nil { buf = "" }
        captureDepth += 1
    }

    /// Closes one capture level and returns the collapsed text; the buffer survives while an outer
    /// capture (a P inside a TD) is still open.
    private func endCapture() -> String {
        captureDepth = max(0, captureDepth - 1)
        let t = Self.collapse(buf ?? "")
        if captureDepth == 0 { buf = nil }
        return t
    }

    private func finishSection(_ n: String) {
        defer { secNumber = nil }
        var title = secTitle
        if !secIsAppendix {
            // "§ 91.103 Preflight action." → "Preflight action."
            if let r = title.range(of: n) { title = String(title[r.upperBound...]) }
            title = title.trimmingCharacters(in: CharacterSet(charactersIn: "§ ").union(.whitespaces))
        }
        let reserved = title.contains("[Reserved]") && secParas.isEmpty
        guard !reserved, !n.isEmpty else { return }
        let number = n
        if secIsAppendix, let dash = title.range(of: "—") {
            title = String(title[dash.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        // Paragraph levels, now that every paragraph of the section is known.
        let levels = CFRIndent.levels(pTexts)
        let pieces = html.components(separatedBy: Self.levelMark)
        var out = pieces.first ?? ""
        for (i, piece) in pieces.dropFirst().enumerated() { out += "lvl\(i < levels.count ? levels[i] : 0)" + piece }
        // eCFR writes a continuation row's blank first cell as a space; make it truly empty so the
        // reader can join it to the row above (`td:first-child:empty`).
        out = out.replacingOccurrences(of: #"<td>\s*</td>"#, with: "<td></td>", options: .regularExpression)
        // Appendices and SFARs sit outside the subparts even when they follow the last one.
        result.sections.append(CFRSection(number: number, title: title, subpart: secIsAppendix ? nil : subpart,
                                          paragraphs: secParas, html: out.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    static func collapse(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// How deeply a CFR paragraph is nested, from its designator: (a) → 1, (1) → 2, (i) → 3, (A) → 4.
///
/// `(i)`, `(v)` and `(x)` are both letters and roman numerals. After `(h)`, `(u)` or `(w)` the
/// paragraphs that FOLLOW decide: `(ii)` next means a roman list, anything else the next letter.
enum CFRIndent {
    static func levels(_ paragraphs: [String]) -> [Int] {
        let ds = paragraphs.map(designator)
        var out: [Int] = []
        var lastLetter: String?
        var lastRoman: String?
        for (i, p) in paragraphs.enumerated() {
            var lvl = level(of: p)
            if lvl == 3, let d = ds[i], let s = ambiguous[d], lastLetter == s.letterBefore,
               startsNumber(p, after: d) || isNextLetter(s, following: ds[(i + 1)...], lastRoman: lastRoman) { lvl = 1 }
            switch lvl {
            case 1: lastLetter = ds[i]; lastRoman = nil
            case 2: lastRoman = nil
            case 3: lastRoman = ds[i]
            default: break
            }
            out.append(lvl)
        }
        return out
    }

    private struct Neighbours { let letterBefore, letterAfter: String; let romanBefore: String?; let romanAfter: String }
    private static let ambiguous: [String: Neighbours] = [
        "i": .init(letterBefore: "h", letterAfter: "j", romanBefore: nil, romanAfter: "ii"),
        "v": .init(letterBefore: "u", letterAfter: "w", romanBefore: "iv", romanAfter: "vi"),
        "x": .init(letterBefore: "w", letterAfter: "y", romanBefore: "ix", romanAfter: "xi"),
    ]

    /// Reads ahead to the next lower-case designator. A number met first ends a roman list, unless it
    /// sits under a capital: (i)(A)(1).
    private static func isNextLetter(_ s: Neighbours, following: ArraySlice<String?>, lastRoman: String?) -> Bool {
        var underCapital = false
        scan: for case let d? in following {
            if d.allSatisfy(\.isNumber) { if underCapital { continue } else { break scan } }
            if d.allSatisfy(\.isUppercase) { underCapital = true; continue }
            if d == s.romanAfter { return false }
            if d == s.letterAfter { return true }
            if d.allSatisfy(\.isLowercase) { break scan }
        }
        return s.romanBefore == nil || lastRoman != s.romanBefore
    }

    /// "(i)(1) …": numbers hang from letters, never from roman numerals.
    private static func startsNumber(_ p: String, after d: String) -> Bool {
        designator(p.dropFirst(d.count + 2).trimmingCharacters(in: .whitespaces))?.allSatisfy(\.isNumber) ?? false
    }

    static func designator(_ p: String) -> String? {
        guard p.hasPrefix("("), let close = p.firstIndex(of: ")") else { return nil }
        let inner = p[p.index(after: p.startIndex)..<close]
        guard !inner.isEmpty, inner.count <= 5 else { return nil }
        return String(inner)
    }

    /// The level a designator has on its own; `levels` settles (i), (v) and (x).
    static func level(of p: String) -> Int {
        guard let d = designator(p) else { return 0 }
        if d.allSatisfy(\.isNumber) { return 2 }
        let romans: Set<Character> = ["i", "v", "x"]
        if d.allSatisfy({ $0.isLowercase }) {
            return d.allSatisfy({ romans.contains($0) }) ? 3 : 1
        }
        if d.allSatisfy({ $0.isUppercase }) { return 4 }
        return 0
    }
}

// MARK: - AIM

/// What is stored alongside the AIM PDF.
struct AIMEdition: Codable, Sendable, Equatable {
    let sourceURL: String
    /// The PDF's own title, from its outline — "AIM Basic with Chg1, Chg2, and Chg3 dtd July 9, 2026".
    let edition: String
    let lastModified: String?
    let bytes: Int64
    let downloaded: Date
}

enum AIMSource {
    static let publicationsPage = URL(string: "https://www.faa.gov/air_traffic/publications/")!

    /// The consolidated AIM link on the publications page. The page also links each change on its
    /// own ("AIM_Chg_3_dtd_7-9-26.pdf") — those are only the changed pages, so only `aim_basic…` counts.
    static func discover(inHTML html: String, base: URL = publicationsPage) -> URL? {
        let pattern = #"href\s*=\s*"([^"]*aim_basic[^"]*\.pdf)""#
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        return URL(string: String(html[r]).replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?.absoluteURL
    }

    /// The edition title from the PDF's outline (its first top-level bookmark), else the document
    /// title, else a name made from the file name.
    static func editionLabel(_ doc: PDFDocument, url: URL) -> String {
        if let first = doc.outlineRoot?.child(at: 0)?.label?.trimmingCharacters(in: .whitespacesAndNewlines),
           first.localizedCaseInsensitiveContains("AIM") { return first }
        if let t = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String, !t.isEmpty { return t }
        return url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
    }

    /// Whether the FAA has published something other than what is on the device.
    static func isNewer(remoteURL: URL, remoteLastModified: String?, than stored: AIMEdition) -> Bool {
        if remoteURL.absoluteString != stored.sourceURL { return true }
        if let r = remoteLastModified, let s = stored.lastModified, r != s { return true }
        return false
    }
}

// MARK: - Library

/// Downloads, stores and checks the currency of the AIM and the FAR parts.
///
/// Storage is `Application Support/faraim/` — persisted, like `PlateStore`, because a reference the
/// OS can purge is not one a pilot can rely on with no signal. Every write is download-to-temp,
/// validate, then move, so a failed or cut-off update never replaces a good copy.
@MainActor
final class FARAIMLibrary: ObservableObject {
    static let shared = FARAIMLibrary()

    @Published private(set) var aim: AIMEdition?
    @Published private(set) var parts: [String: CFRDocument] = [:]
    /// Ids being downloaded ("aim" or a part id).
    @Published private(set) var busy: Set<String> = []
    /// Ids with a newer version at the source, from the last `checkForUpdates`, and ids whose stored
    /// copy needs downloading again (`localUpdates`).
    @Published private(set) var updates: Set<String> = []
    /// The last check found a newer AIM PDF than the one stored.
    @Published private(set) var aimPDFSuperseded = false
    @Published private(set) var lastChecked: Date?
    /// One line for the pilot when something did not happen. Never "failed" alone — says why.
    @Published var message: String?
    /// The AIM's text edition (HTML pages + figures), when downloaded.
    @Published private(set) var aimText: AIMTextIndex?
    /// 0…1 while the AIM's pages and figures download; nil otherwise.
    @Published private(set) var aimProgress: Double?
    /// Where each paragraph sits in the PDF. Built once per edition, off the main thread.
    @Published private(set) var aimPageMap: AIMPageMap?

    static let aimID = "aim"

    let dir: URL

    init(directory: URL? = nil) {
        if let directory { dir = directory } else {
            let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true))
                ?? FileManager.default.temporaryDirectory
            dir = base.appendingPathComponent("faraim", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        loadFromDisk()
    }

    var aimURL: URL { dir.appendingPathComponent("aim.pdf") }
    private var aimMetaURL: URL { dir.appendingPathComponent("aim.json") }
    private func partURL(_ p: RegulationPart) -> URL { dir.appendingPathComponent("cfr-\(p.id).json") }
    /// The AIM's HTML pages and their `images/`.
    var aimHTMLDir: URL { dir.appendingPathComponent("aim_html", isDirectory: true) }
    private var aimTextIndexURL: URL { aimHTMLDir.appendingPathComponent("index.json") }
    private var aimPageMapURL: URL { dir.appendingPathComponent("aim_pagemap.json") }
    /// FAR figures (`/graphics/…` on eCFR), referenced from section HTML as `cfr-graphics/<name>`.
    var cfrGraphicsDir: URL { dir.appendingPathComponent("cfr-graphics", isDirectory: true) }

    var hasAnything: Bool { aim != nil || !parts.isEmpty }
    /// Something Ask can read. The AIM PDF alone is not indexed.
    var hasSearchableText: Bool { aimText != nil || !parts.isEmpty }

    /// The text edition is older than the PDF (an update stopped part way), or was read by an older
    /// parser and could not be read again from its stored pages.
    var aimTextBehind: Bool {
        guard let t = aimText, let aim else { return false }
        return t.downloaded < aim.downloaded || (t.isStale && aimRebuild == nil)
    }

    /// What needs downloading again whatever the source says.
    private var localUpdates: Set<String> {
        Set(parts.values.filter(\.isStale).map(\.part.id)).union(aimTextBehind ? [Self.aimID] : [])
    }

    private func refreshAIMBadge() {
        if aimPDFSuperseded || aimTextBehind { updates.insert(Self.aimID) } else { updates.remove(Self.aimID) }
    }

    /// Downloaded parts in catalog order.
    var downloadedParts: [CFRDocument] {
        RegulationPart.catalog.compactMap { parts[$0.id] }
    }

    /// Whether a passage comes from a FAR part an older parser read, so its figures can be wrong.
    func isStale(_ t: ReferenceTarget) -> Bool {
        guard case .far(let id, _) = t else { return false }
        return parts[id]?.isStale == true
    }

    var storageBytes: Int64 { Self.bytes(under: dir) }

    nonisolated static func bytes(under url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    private func loadFromDisk() {
        let dec = JSONDecoder()
        if FileManager.default.fileExists(atPath: aimURL.path),
           let d = try? Data(contentsOf: aimMetaURL), let m = try? dec.decode(AIMEdition.self, from: d) {
            aim = m
        }
        if let d = try? Data(contentsOf: aimTextIndexURL) { aimText = try? dec.decode(AIMTextIndex.self, from: d) }
        if let d = try? Data(contentsOf: aimPageMapURL) { aimPageMap = try? dec.decode(AIMPageMap.self, from: d) }
        var loaded: [String: CFRDocument] = [:]
        for p in RegulationPart.catalog {
            if let d = try? Data(contentsOf: partURL(p)), let doc = try? dec.decode(CFRDocument.self, from: d) {
                loaded[p.id] = doc
            }
        }
        parts = loaded
        rebuildStaleAIMText()
        updates = localUpdates
    }

    private var aimRebuild: Task<Void, Never>?

    /// Reads the stored AIM pages again when an older parser made the index, which could file a
    /// paragraph's text under the paragraph before it. No download needed.
    private func rebuildStaleAIMText() {
        guard let old = aimText, old.isStale else { return }
        let dir = aimHTMLDir, out = aimTextIndexURL
        aimRebuild = Task { [weak self] in
            let fresh = await Task.detached(priority: .userInitiated) { () -> (AIMTextIndex, Data)? in
                guard let i = old.reparsed(from: dir), let d = try? JSONEncoder().encode(i) else { return nil }
                return (i, d)
            }.value
            guard let self else { return }
            self.aimRebuild = nil
            // A download or a delete may have replaced it meanwhile.
            if let fresh, self.aimText?.downloaded == old.downloaded {
                try? fresh.1.write(to: out, options: .atomic)
                self.aimText = fresh.0
            }
            self.refreshAIMBadge()
        }
    }

    /// Waits for a rebuild in progress, so Ask never indexes the old reading.
    func aimTextReady() async { await aimRebuild?.value }

    // MARK: Policy

    /// The Wi-Fi-only / offline gate every bulk download in the app goes through. Returns false and
    /// says why when refused.
    private func allowed() async -> Bool {
        let v = await DownloadPolicy.shared.verdict(.userInitiated)
        if let why = v.explanation { message = why; return false }
        return true
    }

    // MARK: AIM

    func downloadAIM() async {
        guard !busy.contains(Self.aimID), await allowed() else { return }
        busy.insert(Self.aimID); defer { busy.remove(Self.aimID) }
        message = nil
        await downloadAIM(from: await discoverAIM())
    }

    /// `src` is nil when the publications page could not be read. There is no built-in link to fall
    /// back on: it would install a superseded edition as the current one.
    func downloadAIM(from src: URL?) async {
        guard let src else {
            message = "Could not find the current AIM on the FAA’s publications page. Try again later."
                + (aim == nil ? "" : " The copy on this device is unchanged.")
            return
        }
        do {
            var req = URLRequest(url: src)
            req.timeoutInterval = 600
            let (tmp, resp) = try await NetworkActivity.download(for: req, "AIM", .other, .normal)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                try? FileManager.default.removeItem(at: tmp)
                message = "The FAA did not send the AIM. Try again later."; return
            }
            guard let doc = PDFDocument(url: tmp), doc.pageCount > 100 else {
                try? FileManager.default.removeItem(at: tmp)
                message = "The AIM download was incomplete. Try again."; return
            }
            let edition = AIMSource.editionLabel(doc, url: src)
            let bytes = Int64((try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            try? FileManager.default.removeItem(at: aimURL)
            try FileManager.default.moveItem(at: tmp, to: aimURL)
            var dst = aimURL
            var rv = URLResourceValues(); rv.isExcludedFromBackup = true
            try? dst.setResourceValues(rv)
            let meta = AIMEdition(sourceURL: src.absoluteString, edition: edition,
                                  lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                                  bytes: bytes, downloaded: Date())
            try JSONEncoder().encode(meta).write(to: aimMetaURL, options: .atomic)
            aim = meta
            aimPDFSuperseded = false
            try? FileManager.default.removeItem(at: aimPageMapURL)
            aimPageMap = nil
        } catch {
            message = "The AIM download stopped: \(error.localizedDescription)"
            return
        }
        // The text edition and its figures. A failure here keeps the PDF and says so.
        await downloadAIMText()
        refreshAIMBadge()    // stays on while the text is older than the PDF
        await buildAIMPageMapIfNeeded()
    }

    /// Downloads the HTML edition: the index page, every section and appendix page, and every figure
    /// they use, into a staging folder that replaces `aim_html/` only when complete.
    private func downloadAIMText() async {
        let fm = FileManager.default
        let staging = dir.appendingPathComponent("aim_html.partial", isDirectory: true)
        try? fm.removeItem(at: staging)
        try? fm.createDirectory(at: staging.appendingPathComponent("images"), withIntermediateDirectories: true)
        aimProgress = 0
        defer { aimProgress = nil }
        do {
            let indexHTML = try await Self.fetchText(AIMHTML.indexURL, label: "AIM contents")
            let files = AIMHTML.pageFiles(inIndex: indexHTML)
            guard files.count > 20 else { throw FARAIMError.unreadable }
            // Pages, a few at a time.
            var bodies: [String: String] = [:]
            var done = 0
            let total = Double(files.count) * 1.6   // figures are the larger share; this is only the bar
            try await withThrowingTaskGroup(of: (String, String).self) { group in
                var it = files.makeIterator()
                func add() { if let f = it.next() { group.addTask { (f, try await Self.fetchText(AIMHTML.base.appendingPathComponent(f), label: "AIM page")) } } }
                for _ in 0..<6 { add() }
                while let (f, html) = try await group.next() {
                    guard let body = AIMHTML.mainContent(html) else { throw FARAIMError.unreadable }
                    bodies[f] = body
                    done += 1; aimProgress = Double(done) / total
                    add()
                }
            }
            let pages = files.compactMap { f in bodies[f].map { AIMHTML.page(file: f, body: $0) } }
            guard Self.isSearchable(pages) else { throw FARAIMError.unreadable }
            for (i, p) in pages.enumerated() {
                let html = AIMHTML.storedPage(body: bodies[p.file] ?? "", previous: i > 0 ? pages[i - 1] : nil,
                                              next: i + 1 < pages.count ? pages[i + 1] : nil)
                try html.write(to: staging.appendingPathComponent(p.file), atomically: true, encoding: .utf8)
            }
            // Figures.
            let images = Array(Set(bodies.values.flatMap(AIMHTML.images))).sorted()
            var missing = 0, got = 0
            await withTaskGroup(of: Bool.self) { group in
                var it = images.makeIterator()
                func add() {
                    if let rel = it.next() {
                        group.addTask {
                            let dst = staging.appendingPathComponent(rel)
                            var req = URLRequest(url: AIMHTML.base.appendingPathComponent(rel)); req.timeoutInterval = 30
                            guard let (tmp, resp) = try? await Self.retrying({
                                try await NetworkActivity.download(for: req, "AIM figure", .other, .normal)
                            }) else { return false }
                            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
                            try? FileManager.default.removeItem(at: dst)
                            return (try? FileManager.default.moveItem(at: tmp, to: dst)) != nil
                        }
                    }
                }
                for _ in 0..<8 { add() }
                while let ok = await group.next() {
                    if !ok { missing += 1 }
                    got += 1
                    aimProgress = (Double(files.count) + Double(got) / Double(max(images.count, 1)) * Double(files.count) * 0.6) / total
                    add()
                }
            }
            let index = AIMTextIndex(edition: AIMHTML.edition(inIndex: indexHTML), pages: pages,
                                     downloaded: Date(), missingFigures: missing)
            try JSONEncoder().encode(index).write(to: staging.appendingPathComponent("index.json"))
            var s = staging
            var rv = URLResourceValues(); rv.isExcludedFromBackup = true
            try? s.setResourceValues(rv)
            try? fm.removeItem(at: aimHTMLDir)
            try fm.moveItem(at: staging, to: aimHTMLDir)
            aimText = index
            if missing > 0 { message = "\(missing) of the AIM’s \(images.count) figures did not download. The PDF has them all." }
        } catch {
            try? fm.removeItem(at: staging)
            message = "The AIM’s text pages did not download (\(error.localizedDescription)). The PDF is ready; try again for the text."
        }
    }

    /// Pages with no paragraphs still open but cannot be searched, which is what a change to the FAA's heading
    /// markup looks like. Such a download must not replace a good copy. The AIM has about 430 paragraphs.
    nonisolated static let minAIMParagraphs = 300
    nonisolated static func isSearchable(_ pages: [AIMTextPage]) -> Bool {
        pages.reduce(0) { $0 + $1.paragraphs.count } >= minAIMParagraphs
    }

    /// The text edition on its own, for a device that has the PDF but not the text, or older text.
    func downloadAIMTextEdition() async {
        guard aim != nil, !busy.contains(Self.aimID), await allowed() else { return }
        busy.insert(Self.aimID); defer { busy.remove(Self.aimID) }
        message = nil
        await downloadAIMText()
        refreshAIMBadge()
        await buildAIMPageMapIfNeeded()
    }

    /// Indexes paragraph headings in the PDF so text and PDF can open at the same place. Cheap to
    /// call; does nothing when the map exists or either half is missing.
    func buildAIMPageMapIfNeeded() async {
        guard aimPageMap == nil, aim != nil else { return }
        // Already running (it starts by itself after a download): wait for it, so a reader switching to the
        // PDF meanwhile still lands on the paragraph being read. Bounded: two minutes.
        if busy.contains("aimmap") {
            for _ in 0..<1200 where busy.contains("aimmap") {
                guard (try? await Task.sleep(nanoseconds: 100_000_000)) != nil else { return }
            }
            return
        }
        busy.insert("aimmap"); defer { busy.remove("aimmap") }
        let url = aimURL, out = aimPageMapURL
        let map = await Task.detached(priority: .utility) { () -> AIMPageMap? in
            guard let doc = PDFDocument(url: url) else { return nil }
            let m = AIMPageMap.build(doc)
            try? JSONEncoder().encode(m).write(to: out, options: .atomic)
            return m
        }.value
        aimPageMap = map
    }

    /// Seconds between tries. The FAA's site refuses some requests in a burst (403) and leaves others unanswered
    /// while it serves the rest, and one lost page out of 53 used to throw away the whole text edition.
    nonisolated private static let retryWaits: [UInt64] = [2, 10, 30]
    nonisolated static func worthRetrying(_ resp: URLResponse) -> Bool {
        guard let code = (resp as? HTTPURLResponse)?.statusCode else { return false }
        return code == 403 || code == 429 || (500...599).contains(code)
    }
    nonisolated static func worthRetrying(_ error: Error) -> Bool {
        [.timedOut, .networkConnectionLost].contains((error as? URLError)?.code)
    }

    /// `load`, tried again while the answer is a refusal, a server fault or silence.
    nonisolated static func retrying<T>(waits: [UInt64] = retryWaits,
                                        _ load: () async throws -> (T, URLResponse)) async throws -> (T, URLResponse) {
        for wait in waits {
            do {
                let out = try await load()
                guard worthRetrying(out.1) else { return out }
            } catch { guard worthRetrying(error) else { throw error } }
            try await Task.sleep(nanoseconds: wait * 1_000_000_000)
        }
        return try await load()
    }

    nonisolated private static func fetchText(_ url: URL, label: String) async throws -> String {
        var req = URLRequest(url: url); req.timeoutInterval = 20      // silence, not the whole transfer
        let (data, resp) = try await retrying { try await NetworkActivity.data(for: req, label, .other, .normal) }
        try ok(resp)
        guard let s = String(data: data, encoding: .utf8) else { throw FARAIMError.unreadable }
        return s
    }

    private func discoverAIM() async -> URL? {
        var req = URLRequest(url: AIMSource.publicationsPage)
        req.timeoutInterval = 20
        guard let (data, resp) = try? await Self.retrying({ try await NetworkActivity.data(for: req, "AIM edition", .other, .normal) }),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: data, encoding: .utf8) else { return nil }
        return AIMSource.discover(inHTML: html)
    }

    func deleteAIM() {
        try? FileManager.default.removeItem(at: aimURL)
        try? FileManager.default.removeItem(at: aimMetaURL)
        try? FileManager.default.removeItem(at: aimHTMLDir)
        try? FileManager.default.removeItem(at: aimPageMapURL)
        aim = nil
        aimText = nil
        aimPageMap = nil
        aimPDFSuperseded = false
        updates.remove(Self.aimID)
    }

    // MARK: FARs

    func download(_ part: RegulationPart) async {
        await download([part])
    }

    func downloadRecommended() async {
        await download(RegulationPart.catalog.filter { $0.recommended && parts[$0.id] == nil })
    }

    func download(_ list: [RegulationPart]) async {
        let todo = list.filter { !busy.contains($0.id) }
        guard !todo.isEmpty, await allowed() else { return }
        todo.forEach { busy.insert($0.id) }
        defer { todo.forEach { busy.remove($0.id) } }
        message = nil
        var asOf: [Int: String] = [:]
        do { asOf = try await Self.titleDates() } catch {
            message = "Could not reach eCFR: \(error.localizedDescription)"; return
        }
        for p in todo {
            guard let date = asOf[p.title] else { message = "eCFR did not list Title \(p.title)."; continue }
            do {
                let (doc, graphics) = try await Self.fetch(p, asOf: date)
                await Self.fetchGraphics(graphics, into: cfrGraphicsDir)
                try JSONEncoder().encode(doc).write(to: partURL(p), options: .atomic)
                parts[p.id] = doc
                updates.remove(p.id)
            } catch {
                message = "\(p.shortLabel) did not download: \(error.localizedDescription)"
            }
        }
    }

    func delete(_ part: RegulationPart) {
        try? FileManager.default.removeItem(at: partURL(part))
        parts[part.id] = nil
        updates.remove(part.id)
    }

    func deleteAll() {
        deleteAIM()
        RegulationPart.catalog.forEach(delete)
    }

    // MARK: Updates

    /// Asks the FAA and eCFR whether anything on the device has been superseded. Small requests
    /// only (a web page, a HEAD, and a JSON per part) — never downloads the content itself.
    func checkForUpdates() async {
        guard hasAnything, await allowed() else { return }
        busy.insert("check"); defer { busy.remove("check") }
        let started = Date()
        var newer: [String: Bool] = [:]    // absent = could not be checked
        if let stored = aim { newer[Self.aimID] = await aimIsSuperseded(stored) }
        for doc in downloadedParts {
            if let amended = try? await Self.latestAmendment(doc.part) { newer[doc.part.id] = amended > doc.amendedOn }
        }
        applyCheck(newer, started: started)
    }

    /// nil when the FAA could not be asked.
    private func aimIsSuperseded(_ stored: AIMEdition) async -> Bool? {
        guard let remote = await discoverAIM() else { return nil }
        if AIMSource.isNewer(remoteURL: remote, remoteLastModified: nil, than: stored) { return true }
        var head = URLRequest(url: remote); head.httpMethod = "HEAD"; head.timeoutInterval = 30
        guard let (_, resp) = try? await NetworkActivity.data(for: head, "AIM edition", .other, .normal),
              let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return AIMSource.isNewer(remoteURL: remote, remoteLastModified: http.value(forHTTPHeaderField: "Last-Modified"), than: stored)
    }

    /// Records what a check learned: id → whether the source has something newer. An id that is
    /// missing was not checked, so it keeps the badge it had and is never called current. Anything
    /// downloaded since `started` is current: the answer was about the copy it replaced.
    func applyCheck(_ answers: [String: Bool], started: Date = .distantFuture) {
        var newer = answers
        if let aim, aim.downloaded >= started { newer[Self.aimID] = false }
        for doc in downloadedParts where doc.downloaded >= started { newer[doc.part.id] = false }
        var onDevice = downloadedParts.map { ($0.part.id, $0.part.shortLabel) }
        if aim != nil { onDevice.insert((Self.aimID, "the AIM"), at: 0) }
        let unchecked = onDevice.filter { newer[$0.0] == nil }
        if aim != nil, let a = newer[Self.aimID] { aimPDFSuperseded = a }    // it may have been deleted meanwhile
        updates = Set(onDevice.map(\.0).filter { newer[$0] == true })
            .union(updates.intersection(unchecked.map(\.0)))
            .union(localUpdates)
        refreshAIMBadge()
        if unchecked.isEmpty {
            lastChecked = Date()
            message = updates.isEmpty ? "Everything downloaded is current." : nil
        } else if unchecked.count == onDevice.count {
            message = "Could not check for updates because the FAA and eCFR sites did not answer. What is on this device may be out of date."
        } else {
            message = "Could not check \(unchecked.map(\.1).joined(separator: ", ")) for updates. Try again later."
        }
    }

    func installUpdates() async {
        var aimMessage: String?
        if updates.contains(Self.aimID) {
            // Only the text is behind: leave the PDF, which is current, alone.
            if aimTextBehind && !aimPDFSuperseded { await downloadAIMTextEdition() } else { await downloadAIM() }
            aimMessage = message
        }
        await download(RegulationPart.catalog.filter { updates.contains($0.id) })
        if message == nil { message = aimMessage }
    }

    // MARK: eCFR

    private static let api = "https://www.ecfr.gov/api/versioner/v1"

    /// Title number → the date eCFR is current to ("up_to_date_as_of"), which the full-text endpoint
    /// needs: it serves a dated snapshot, not "current".
    static func titleDates() async throws -> [Int: String] {
        struct Titles: Decodable { let titles: [T]; struct T: Decodable { let number: Int; let up_to_date_as_of: String? } }
        let req = URLRequest(url: URL(string: "\(api)/titles.json")!, timeoutInterval: 30)
        let (data, resp) = try await NetworkActivity.data(for: req, "eCFR titles", .other, .normal)
        try ok(resp)
        let t = try JSONDecoder().decode(Titles.self, from: data)
        return Dictionary(t.titles.compactMap { x in x.up_to_date_as_of.map { (x.number, $0) } },
                          uniquingKeysWith: { a, _ in a })
    }

    static func latestAmendment(_ p: RegulationPart) async throws -> String {
        struct Versions: Decodable { let meta: Meta; struct Meta: Decodable { let latest_amendment_date: String? } }
        let req = URLRequest(url: URL(string: "\(api)/versions/title-\(p.title).json?part=\(p.part)")!, timeoutInterval: 30)
        let (data, resp) = try await NetworkActivity.data(for: req, "\(p.shortLabel) version", .other, .normal)
        try ok(resp)
        guard let date = try JSONDecoder().decode(Versions.self, from: data).meta.latest_amendment_date else { throw FARAIMError.unreadable }
        return date
    }

    /// Figures a part references, from eCFR's `/graphics/`. Best effort: a missing figure shows as a
    /// broken image with its caption, and the section links to eCFR.
    static func fetchGraphics(_ paths: [String], into dir: URL) async {
        guard !paths.isEmpty else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for path in paths {
            let name = (path as NSString).lastPathComponent
            let dst = dir.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: dst.path),
                  let url = URL(string: path, relativeTo: URL(string: "https://www.ecfr.gov/"))?.absoluteURL else { continue }
            if let (tmp, resp) = try? await NetworkActivity.download(for: URLRequest(url: url, timeoutInterval: 60), "FAR figure", .other, .normal),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                try? FileManager.default.moveItem(at: tmp, to: dst)
            }
        }
    }

    static func fetch(_ p: RegulationPart, asOf: String) async throws -> (CFRDocument, [String]) {
        let amended = (try? await latestAmendment(p)) ?? asOf
        let url = URL(string: "\(api)/full/\(asOf)/title-\(p.title).xml?part=\(p.part)")!
        let req = URLRequest(url: url, timeoutInterval: 120)
        let (data, resp) = try await NetworkActivity.data(for: req, p.shortLabel, .other, .normal)
        try ok(resp)
        let parsed = await Task.detached(priority: .userInitiated) { CFRParser.parse(data) }.value
        guard let r = parsed, !r.sections.isEmpty else { throw FARAIMError.unreadable }
        return (CFRDocument(part: p, heading: r.heading, subparts: r.subparts, sections: r.sections,
                            asOf: asOf, amendedOn: amended, downloaded: Date()), r.graphics)
    }

    nonisolated private static func ok(_ resp: URLResponse) throws {
        guard let h = resp as? HTTPURLResponse else { throw FARAIMError.http(0) }
        guard h.statusCode == 200 else { throw FARAIMError.http(h.statusCode) }
    }
}

enum FARAIMError: LocalizedError {
    case http(Int), unreadable
    var errorDescription: String? {
        switch self {
        case .http(let c): return "the server answered \(c)"
        case .unreadable:  return "the text could not be read"
        }
    }
}
