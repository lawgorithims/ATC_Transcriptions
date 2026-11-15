import Foundation
import PDFKit

/// The FAR/AIM, fetched from the two government sources the printed book is compiled from, so the
/// copy on the device is whatever is current at the source rather than whatever edition a publisher
/// last printed.
///
/// - **AIM**: the FAA's consolidated PDF (basic edition with every change folded in), from
///   `faa.gov/air_traffic/publications`. Its file name changes with each change ("…_chg1_chg2_and_chg3_
///   dtd_7_9_26…"), so the link is DISCOVERED by reading the publications page, never hard-coded —
///   `fallbackAIMURL` is only used when the page cannot be read. The PDF carries a full bookmark
///   outline (chapter › section › paragraph), which the reader uses as its contents.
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

    /// Lower-cased once, for search. Not stored.
    func matches(_ q: String) -> Bool {
        number.localizedCaseInsensitiveContains(q) || title.localizedCaseInsensitiveContains(q)
    }
    func bodyMatch(_ q: String) -> String? {
        paragraphs.first { $0.localizedCaseInsensitiveContains(q) }
    }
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
        case "SU": html += "<sup>"; return "</sup>"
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
/// `(i)`, `(v)` and `(x)` are both letters and roman numerals; the previous level decides — after
/// `(h)` at level 1, `(i)` is the next letter, otherwise it opens a roman list under a number.
enum CFRIndent {
    static func levels(_ paragraphs: [String]) -> [Int] {
        var out: [Int] = []
        var lastLetter: Character?
        var last = 0
        for p in paragraphs {
            let lvl = level(of: p, lastLetter: lastLetter, previous: last)
            if lvl == 1, let d = designator(p), let c = d.first { lastLetter = c }
            out.append(lvl)
            if lvl > 0 { last = lvl }
        }
        return out
    }

    static func designator(_ p: String) -> String? {
        guard p.hasPrefix("("), let close = p.firstIndex(of: ")") else { return nil }
        let inner = p[p.index(after: p.startIndex)..<close]
        guard !inner.isEmpty, inner.count <= 5 else { return nil }
        return String(inner)
    }

    static func level(of p: String, lastLetter: Character?, previous: Int) -> Int {
        guard let d = designator(p) else { return 0 }
        if d.allSatisfy(\.isNumber) { return 2 }
        let romans: Set<Character> = ["i", "v", "x"]
        if d.allSatisfy({ $0.isLowercase }) {
            if d.count == 1, let c = d.first, !romans.contains(c) { return 1 }
            if d.allSatisfy({ romans.contains($0) }) {
                // Single (i)/(v)/(x) continuing a letter run: (h)→(i), (u)→(v), (w)→(x).
                if d.count == 1, let c = d.first?.asciiValue, let l = lastLetter?.asciiValue,
                   l == c - 1, previous == 1 { return 1 }
                return 3
            }
            return 1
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
    /// Used only when the publications page cannot be read. Correct as of 2026-11-15.
    static let fallbackAIMURL = URL(string: "https://www.faa.gov/air_traffic/publications/media/aim_basic_w_chg1_chg2_and_chg3_dtd_7_9_26_notice_to_airmen.pdf")!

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
    /// Ids with a newer version at the source, from the last `checkForUpdates`.
    @Published private(set) var updates: Set<String> = []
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

    /// Downloaded parts in catalog order.
    var downloadedParts: [CFRDocument] {
        RegulationPart.catalog.compactMap { parts[$0.id] }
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
    }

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
        let src = await discoverAIM() ?? AIMSource.fallbackAIMURL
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
            try? FileManager.default.removeItem(at: aimPageMapURL)
            aimPageMap = nil
        } catch {
            message = "The AIM download stopped: \(error.localizedDescription)"
            return
        }
        // The text edition and its figures. A failure here keeps the PDF and says so.
        await downloadAIMText()
        if aimText != nil { updates.remove(Self.aimID) }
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
                            var req = URLRequest(url: AIMHTML.base.appendingPathComponent(rel)); req.timeoutInterval = 120
                            guard let (tmp, resp) = try? await NetworkActivity.download(for: req, "AIM figure", .other, .normal),
                                  (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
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

    /// The text edition on its own — for a device that has the PDF but not the text.
    func downloadAIMTextEdition() async {
        guard aim != nil, !busy.contains(Self.aimID), await allowed() else { return }
        busy.insert(Self.aimID); defer { busy.remove(Self.aimID) }
        message = nil
        await downloadAIMText()
        await buildAIMPageMapIfNeeded()
    }

    /// Indexes paragraph headings in the PDF so text and PDF can open at the same place. Cheap to
    /// call; does nothing when the map exists or either half is missing.
    func buildAIMPageMapIfNeeded() async {
        guard aimPageMap == nil, aim != nil, !busy.contains("aimmap") else { return }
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

    nonisolated private static func fetchText(_ url: URL, label: String) async throws -> String {
        var req = URLRequest(url: url); req.timeoutInterval = 60
        let (data, resp) = try await NetworkActivity.data(for: req, label, .other, .normal)
        try ok(resp)
        guard let s = String(data: data, encoding: .utf8) else { throw FARAIMError.unreadable }
        return s
    }

    private func discoverAIM() async -> URL? {
        var req = URLRequest(url: AIMSource.publicationsPage)
        req.timeoutInterval = 30
        guard let (data, resp) = try? await NetworkActivity.data(for: req, "AIM edition", .other, .normal),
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
        var found: Set<String> = []
        if let stored = aim, let remote = await discoverAIM() {
            var head = URLRequest(url: remote); head.httpMethod = "HEAD"; head.timeoutInterval = 30
            let lm = (try? await NetworkActivity.data(for: head, "AIM edition", .other, .normal))
                .flatMap { ($0.1 as? HTTPURLResponse)?.value(forHTTPHeaderField: "Last-Modified") }
            if AIMSource.isNewer(remoteURL: remote, remoteLastModified: lm, than: stored) { found.insert(Self.aimID) }
        }
        for doc in downloadedParts {
            if let amended = try? await Self.latestAmendment(doc.part), amended > doc.amendedOn {
                found.insert(doc.part.id)
            }
        }
        updates = found
        lastChecked = Date()
        message = found.isEmpty ? "Everything downloaded is current." : nil
    }

    func installUpdates() async {
        if updates.contains(Self.aimID) { await downloadAIM() }
        await download(RegulationPart.catalog.filter { updates.contains($0.id) })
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
        return try JSONDecoder().decode(Versions.self, from: data).meta.latest_amendment_date ?? ""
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
