import SwiftUI
import PDFKit

/// FAR/AIM as a sheet, with its own navigation and a Done button — how the Plates tab opens it.
struct FARAIMSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FARAIMView()
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .showsEngineBanner()
        .tint(model.palette.accent)
    }
}

/// The FAR/AIM library: what is on the device, how current it is, downloads, and one search across
/// all of it. Pushed inside an existing NavigationStack (Flight Bag) or wrapped by `FARAIMSheet`.
struct FARAIMView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var lib = FARAIMLibrary.shared
    @State private var query = ""
    @State private var confirmDeleteAll = false

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespaces).count >= 2 {
                FARAIMSearchResults(query: query.trimmingCharacters(in: .whitespaces))
            } else {
                if let m = lib.message { messageSection(m) }
                aimSection
                regulationsSection
                if lib.hasAnything { currencySection; storageSection }
                disclaimerSection
            }
        }
        .scrollContentBackground(.hidden)
        .background(model.palette.bg)
        .navigationTitle("FAR/AIM")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { AssistantView() } label: { Label("Ask", systemImage: "text.bubble") }
                    .accessibilityIdentifier("faraim-ask")
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "91.155, “fuel”, “squawk 7600”")
        .confirmationDialog("Delete the downloaded FAR/AIM?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete all", role: .destructive) { lib.deleteAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The AIM and every downloaded part are removed from this device. They can be downloaded again at any time.")
        }
        .accessibilityIdentifier("faraim-library")
    }

    // MARK: sections

    private func messageSection(_ m: String) -> some View {
        Section {
            HStack(alignment: .top) {
                Image(systemName: "info.circle").foregroundStyle(model.palette.warn)
                Text(m).font(.dsLabel).foregroundStyle(model.palette.text)
                Spacer()
                Button { lib.message = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plainHaptic).foregroundStyle(model.palette.textDim)
            }
        }
    }

    private var aimSection: some View {
        let p = model.palette
        // The PDF is current and only the text needs downloading again.
        let textOnly = lib.aimTextBehind && !lib.aimPDFSuperseded
        return Section {
            if let aim = lib.aim {
                NavigationLink {
                    AIMReaderView(start: .resume)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Aeronautical Information Manual").foregroundStyle(p.text)
                            if lib.updates.contains(FARAIMLibrary.aimID) { UpdateBadge(palette: p) }
                        }
                        Text(aim.edition).font(.dsLabelS).foregroundStyle(p.textDim)
                        if let t = lib.aimText {
                            Text("Text edition: \(t.edition)\(t.missingFigures > 0 ? " · \(t.missingFigures) figures missing" : "")")
                                .font(.dsLabelS).foregroundStyle(t.missingFigures > 0 ? p.warn : p.textDim)
                        }
                        Text("Downloaded \(Self.day(aim.downloaded)) · PDF \(Self.bytes(aim.bytes))")
                            .font(.dsLabelS).foregroundStyle(p.textDim)
                    }
                }
                .accessibilityIdentifier("faraim-open-aim")
                .swipeActions { Button("Delete", role: .destructive) { lib.deleteAIM() } }
                if let prog = lib.aimProgress {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Downloading the text edition and its figures…").font(.dsLabel).foregroundStyle(p.textDim)
                        ProgressView(value: prog)
                    }
                } else if lib.aimText == nil || textOnly, !lib.busy.contains(FARAIMLibrary.aimID) {
                    downloadButton(textOnly ? "Update the text edition to match the PDF, about 120 MB"
                                            : "Add the text edition with tables and figures, about 120 MB", busy: false) {
                        Task { await lib.downloadAIMTextEdition() }
                    }
                    .accessibilityIdentifier("faraim-download-aim-text")
                }
                if lib.updates.contains(FARAIMLibrary.aimID), !textOnly {
                    downloadButton("Download the new AIM", busy: lib.busy.contains(FARAIMLibrary.aimID)) {
                        Task { await lib.downloadAIM() }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Aeronautical Information Manual").foregroundStyle(p.text)
                    Text("The FAA’s current edition with every change included: the PDF, plus the text edition with its tables and figures. About 250 MB, best on Wi-Fi.")
                        .font(.dsLabelS).foregroundStyle(p.textDim)
                }
                downloadButton("Download the AIM", busy: lib.busy.contains(FARAIMLibrary.aimID)) {
                    Task { await lib.downloadAIM() }
                }
                .accessibilityIdentifier("faraim-download-aim")
            }
        } header: { Text("AIM") }
    }

    private var regulationsSection: some View {
        let p = model.palette
        let missingRecommended = RegulationPart.catalog.filter { $0.recommended && lib.parts[$0.id] == nil }
        return Section {
            if !missingRecommended.isEmpty {
                downloadButton("Download \(missingRecommended.map(\.shortLabel).joined(separator: ", "))",
                               busy: missingRecommended.contains { lib.busy.contains($0.id) }) {
                    Task { await lib.downloadRecommended() }
                }
                .accessibilityIdentifier("faraim-download-recommended")
            }
            ForEach(RegulationPart.catalog) { part in
                if let doc = lib.parts[part.id] {
                    NavigationLink {
                        CFRPartView(doc: doc)
                    } label: {
                        PartRow(part: part, palette: p, update: lib.updates.contains(part.id),
                                detail: "Amended \(Self.isoDay(doc.amendedOn)) · \(doc.sections.count) sections",
                                warning: doc.isStale ? CFRDocument.staleNote : nil)
                    }
                    .accessibilityIdentifier("faraim-part-\(part.part)")
                    .swipeActions { Button("Delete", role: .destructive) { lib.delete(part) } }
                } else {
                    HStack {
                        PartRow(part: part, palette: p, update: false, detail: nil)
                        Spacer()
                        if lib.busy.contains(part.id) { ProgressView() } else {
                            Button { Task { await lib.download(part) } } label: {
                                Image(systemName: "arrow.down.circle").font(.title3)
                            }
                            .buttonStyle(.plainHaptic).foregroundStyle(p.accent)
                            .accessibilityLabel("Download \(part.shortLabel)")
                        }
                    }
                }
            }
        } header: { Text("Regulations · Title 14 CFR") } footer: {
            Text("From the electronic Code of Federal Regulations, which is updated daily. Swipe a downloaded part to delete it.")
        }
    }

    private var currencySection: some View {
        let checking = lib.busy.contains("check")
        return Section {
            Button {
                Task { await lib.checkForUpdates() }
            } label: {
                HStack {
                    Label("Check for updates", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if checking { ProgressView() }
                }
            }
            .disabled(checking)
            if !lib.updates.isEmpty {
                downloadButton("Install \(lib.updates.count) update\(lib.updates.count == 1 ? "" : "s")",
                               busy: !lib.busy.subtracting(["check"]).isEmpty) {
                    Task { await lib.installUpdates() }
                }
            }
        } header: { Text("Currency") } footer: {
            if let d = lib.lastChecked { Text("Last checked \(Self.time(d)).") }
        }
    }

    private var storageSection: some View {
        Section("Storage") {
            HStack {
                Text("On this device").foregroundStyle(model.palette.text)
                Spacer()
                Text(Self.bytes(lib.storageBytes)).foregroundStyle(model.palette.textDim)
            }
            Button("Delete the downloaded FAR/AIM", role: .destructive) { confirmDeleteAll = true }
        }
    }

    private var disclaimerSection: some View {
        Section {
            EmptyView()
        } footer: {
            Text("Reference copies of the FAA’s AIM (faa.gov) and the eCFR (ecfr.gov), as published on the dates shown. Not an official source — confirm anything you act on against faa.gov and ecfr.gov.")
        }
    }

    private func downloadButton(_ title: String, busy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: "arrow.down.circle")
                Spacer()
                if busy { ProgressView() }
            }
        }
        .disabled(busy)
    }

    // MARK: formatting

    static func bytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
    static func day(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .omitted) }
    static func time(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }
    /// "2026-11-10" → "Nov 10, 2026"; anything else passes through.
    static func isoDay(_ s: String) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        guard let d = f.date(from: s) else { return s }
        let o = DateFormatter(); o.dateStyle = .medium; o.timeZone = TimeZone(identifier: "UTC")
        return o.string(from: d)
    }
}

private struct PartRow: View {
    let part: RegulationPart
    let palette: Palette
    let update: Bool
    let detail: String?
    var warning: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(part.shortLabel).font(.dsHeadline).foregroundStyle(palette.text)
                if update { UpdateBadge(palette: palette) }
            }
            Text(part.name).font(.dsLabelS).foregroundStyle(palette.textDim).lineLimit(2)
            if let detail { Text(detail).font(.dsLabelS).foregroundStyle(palette.textDim) }
            if let warning { Text(warning).font(.dsLabelS).foregroundStyle(palette.warn) }
        }
    }
}

private struct UpdateBadge: View {
    let palette: Palette
    var body: some View {
        Text("UPDATE").font(.dsLabelSBold).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(palette.warn))
    }
}

// MARK: - Search

/// One search over everything downloaded: the FARs (`CFRSearch`), then the AIM (`AIMTextSearch`).
private struct FARAIMSearchResults: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var lib = FARAIMLibrary.shared
    let query: String
    @StateObject private var aimSearch = AIMSearch()

    private struct Hit: Identifiable { let doc: CFRDocument; let section: CFRSection; let snippet: String?; let mark: String?
        var id: String { doc.part.id + section.number } }

    private var farHits: [Hit] {
        let all = lib.downloadedParts.flatMap { doc in doc.sections.map { (doc, $0) } }
        return CFRSearch.search(LibraryQuery(query), in: all.map(\.1)).map {
            Hit(doc: all[$0.index].0, section: all[$0.index].1, snippet: $0.snippet, mark: $0.mark)
        }
    }

    var body: some View {
        let p = model.palette
        let hits = farHits
        if !lib.hasAnything {
            Section { Text("Download the AIM or a part of the FARs to search it.").foregroundStyle(p.textDim) }
        }
        if !hits.isEmpty {
            Section("Regulations · \(hits.count)\(hits.count >= 120 ? "+" : "")") {
                if hits.contains(where: { $0.doc.isStale }) {
                    Text("Some of these parts were stored by an older version of the app. Fractions and tables can be wrong. Install the update to correct them.")
                        .font(.dsLabelS).foregroundStyle(p.warn)
                }
                ForEach(hits) { h in
                    NavigationLink {
                        CFRSectionView(doc: h.doc, section: h.section, highlight: h.mark)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(h.section.label).font(.dsDataMono).foregroundStyle(p.accent)
                                Text(h.section.title).foregroundStyle(p.text).lineLimit(2)
                            }
                            if let s = h.snippet { Text(s).font(.dsLabelS).foregroundStyle(p.textDim).lineLimit(3) }
                        }
                    }
                }
            }
        }
        if let text = lib.aimText {
            let aimHits = AIMTextSearch.search(query, in: text)
            Section {
                ForEach(aimHits) { h in
                    NavigationLink {
                        AIMReaderView(start: .paragraph(h.paragraph.id, highlight: h.mark))
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(h.paragraph.id).font(.dsDataMono).foregroundStyle(p.accent)
                                Text(h.paragraph.title).foregroundStyle(p.text).lineLimit(2)
                            }
                            if let s = h.snippet { Text(s).font(.dsLabelS).foregroundStyle(p.textDim).lineLimit(3) }
                        }
                    }
                }
                if aimHits.isEmpty { Text("No match in the AIM.").foregroundStyle(p.textDim) }
            } header: { Text("AIM · \(aimHits.count)") }
        } else if lib.aim != nil {
            // PDF only (the text edition is not on the device): search the PDF's own text.
            Section {
                if aimSearch.searching && aimSearch.hits.isEmpty { HStack { ProgressView(); Text("Searching the AIM…").foregroundStyle(p.textDim) } }
                ForEach(aimSearch.hits) { h in
                    NavigationLink {
                        AIMReaderView(start: .page(h.page, highlight: query))
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.title).foregroundStyle(h.isHeading ? p.text : p.textDim)
                                .font(h.isHeading ? .body : .dsLabel).lineLimit(3)
                            Text(h.where_).font(.dsLabelS).foregroundStyle(p.textDim)
                        }
                    }
                }
                if !aimSearch.searching && aimSearch.hits.isEmpty {
                    Text(aimSearch.unreadable ? "The AIM PDF could not be opened for search." : "No match in the AIM.")
                        .foregroundStyle(p.textDim)
                }
            } header: { Text("AIM") }
        }
        Color.clear.frame(height: 0).listRowBackground(Color.clear)
            .task(id: query) {
                guard lib.aim != nil, lib.aimText == nil else { return }
                try? await Task.sleep(nanoseconds: 300_000_000)   // debounce typing
                guard !Task.isCancelled else { return }
                await aimSearch.run(query, url: lib.aimURL)
            }
    }

}

/// Searches the AIM off the main thread. Bookmark titles first ("5-1-1. Preflight Preparation"),
/// then text hits with the line they sit on.
@MainActor
final class AIMSearch: ObservableObject {
    struct Hit: Identifiable, Sendable { let id: Int; let title: String; let where_: String; let page: Int; let isHeading: Bool }
    @Published private(set) var hits: [Hit] = []
    @Published private(set) var searching = false
    /// The PDF did not open, which is not the same as finding nothing in it.
    @Published private(set) var unreadable = false
    private let latest = Latest()
    /// Owned here so its copy of the PDF is let go with the search screen.
    private let searcher = AIMSearcher()

    func run(_ q: String, url: URL) async {
        let ticket = latest.next()
        searching = true
        let latest = latest
        let found = await searcher.search(q, url: url) { latest.isCurrent(ticket) }
        guard latest.isCurrent(ticket) else { return }
        hits = found ?? []
        unreadable = found == nil
        searching = false
    }

    /// The number of the newest query, readable from the search actor.
    private final class Latest: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
        func isCurrent(_ i: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return i == n }
    }
}

/// Runs one search at a time on its own copy of the PDF. Two searches on one `PDFDocument` cut each other
/// short, and a short answer reads as "No match" for text that is there.
actor AIMSearcher {
    private var opened: (url: URL, modified: Date, doc: PDFDocument)?

    /// nil when the PDF cannot be opened. A query overtaken while it waited is not searched at all.
    func search(_ q: String, url: URL, isCurrent: @Sendable () -> Bool = { true }) -> [AIMSearch.Hit]? {
        guard isCurrent() else { return [] }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        if opened?.url != url || opened?.modified != modified {
            opened = PDFDocument(url: url).map { (url, modified, $0) }
        }
        guard let doc = opened?.doc else { return nil }
        return Self.search(q, in: doc)
    }

    private static func search(_ q: String, in doc: PDFDocument) -> [AIMSearch.Hit] {
        var out: [AIMSearch.Hit] = []
        var n = 0
        // Headings.
        for node in AIMOutline.flatten(doc) where node.label.localizedCaseInsensitiveContains(q) {
            out.append(.init(id: n, title: node.label, where_: "Page \(node.pageLabel)", page: node.page, isHeading: true)); n += 1
            if out.count >= 25 { break }
        }
        // Text. `findString` walks the whole document; cap what is shown, not what is searched.
        let sels = doc.findString(q, withOptions: [.caseInsensitive])
        var seenPages = Set<Int>()
        for sel in sels.prefix(400) {
            guard let page = sel.pages.first else { continue }
            let idx = doc.index(for: page)
            guard seenPages.insert(idx).inserted else { continue }
            let line = sel.copy() as? PDFSelection ?? sel
            line.extendForLineBoundaries()
            let text = CFRParser.collapse(line.string ?? q)
            let heading = AIMOutline.heading(for: idx, in: doc) ?? "AIM"
            out.append(.init(id: n, title: text, where_: "\(heading) · page \(page.label ?? "\(idx + 1)")", page: idx, isHeading: false)); n += 1
            if seenPages.count >= 60 { break }
        }
        return out
    }
}

/// One opened copy of the AIM per file, shared by the reader and the outline. Search keeps its own (`AIMSearcher`).
enum AIMDocumentCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (URL, Date, PDFDocument)?

    static func document(_ url: URL) -> PDFDocument? {
        lock.lock(); defer { lock.unlock() }
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        if let c = cached, c.0 == url, c.1 == mtime { return c.2 }
        guard let d = PDFDocument(url: url) else { return nil }
        cached = (url, mtime, d)
        return d
    }
}

// MARK: - AIM outline

struct AIMOutlineNode: Identifiable, Hashable {
    let id: String
    let label: String
    let page: Int
    let pageLabel: String
    var children: [AIMOutlineNode]?
}

enum AIMOutline {
    static func tree(_ doc: PDFDocument) -> [AIMOutlineNode] {
        guard let root = doc.outlineRoot else { return [] }
        return children(of: root, doc: doc, path: "")
    }

    private static func children(of o: PDFOutline, doc: PDFDocument, path: String) -> [AIMOutlineNode] {
        (0..<o.numberOfChildren).compactMap { i in
            guard let c = o.child(at: i) else { return nil }
            let page = c.destination?.page
            let idx = page.map { doc.index(for: $0) } ?? 0
            let kids = children(of: c, doc: doc, path: "\(path)/\(i)")
            return AIMOutlineNode(id: "\(path)/\(i)", label: CFRParser.collapse(c.label ?? ""), page: idx,
                                  pageLabel: page?.label ?? "\(idx + 1)", children: kids.isEmpty ? nil : kids)
        }
    }

    static func flatten(_ doc: PDFDocument) -> [AIMOutlineNode] {
        var out: [AIMOutlineNode] = []
        func walk(_ ns: [AIMOutlineNode]) { for n in ns { out.append(n); walk(n.children ?? []) } }
        walk(tree(doc))
        return out
    }

    /// The deepest bookmark at or before a page — "4-1-20. Transponder and ADS-B Out Operation".
    static func heading(for page: Int, in doc: PDFDocument) -> String? {
        flatten(doc).last { $0.page <= page && !$0.label.isEmpty }?.label
    }
}

// MARK: - AIM reader

/// Where the AIM reader opens.
enum AIMStart: Hashable {
    /// Wherever the pilot left off, in the view they last used.
    case resume
    /// A paragraph ("6-4-2"), with a search term to mark.
    case paragraph(String, highlight: String?)
    /// A PDF page (a hit from searching the PDF itself).
    case page(Int, highlight: String?)
}

enum AIMViewMode: String { case text, pdf }

/// Holds the live PDFView so the reader can move it and ask where it is.
@MainActor
final class AIMReaderController: ObservableObject {
    weak var view: PDFView?
    @Published var currentHeading: String = ""
    /// Names the paragraph at a PDF position — set by the reader once the page map is known.
    var labeler: ((Int, Double) -> String?)?

    /// Shows `page`, with the point `y` (PDF space, y up) at the top of the view when given, and
    /// the first match of `highlight` on that page selected.
    func go(page: Int, y: Double? = nil, highlight: String? = nil) {
        guard let v = view, let doc = v.document, let p = doc.page(at: min(max(page, 0), doc.pageCount - 1)) else { return }
        if let q = highlight, !q.isEmpty, let sel = Self.first(q, on: p) {
            v.setCurrentSelection(sel, animate: false)
            v.go(to: sel)
            return
        }
        if let y {
            v.go(to: PDFDestination(page: p, at: CGPoint(x: 0, y: y + 12)))
        } else {
            v.go(to: p)
        }
    }

    /// The page shown at the top of the view, and how far down it the view's top edge is (PDF
    /// space). nil before the document is on screen.
    func position() -> (page: Int, top: Double)? {
        guard let v = view, let doc = v.document else { return nil }
        let probe = CGPoint(x: v.bounds.midX, y: v.safeAreaInsets.top + 4)
        guard let page = v.page(for: probe, nearest: true) else { return nil }
        let pt = v.convert(probe, to: page)
        return (doc.index(for: page), Double(pt.y))
    }

    func find() {
        view?.findInteraction.presentFindNavigator(showingReplace: false)
    }

    private static func first(_ q: String, on page: PDFPage) -> PDFSelection? {
        guard let text = page.string, let r = text.range(of: q, options: .caseInsensitive) else { return nil }
        let ns = NSRange(r, in: text)
        return page.selection(for: ns)
    }
}

/// The AIM, as text (the FAA's HTML edition, with its tables and figures) or as the PDF, with a
/// switch between the two that keeps the place: the paragraph at the top of one is the paragraph
/// at the top of the other.
struct AIMReaderView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var lib = FARAIMLibrary.shared
    let start: AIMStart
    @StateObject private var pdf = AIMReaderController()
    @StateObject private var text = ReaderWebController()
    @State private var mode: AIMViewMode = AIMReaderView.savedMode
    @State private var showContents = false
    @State private var syncing = false
    @State private var started = false
    @Environment(\.openURL) private var openURL

    static let modeKey = "faraim.aim.mode"
    static let lastTextKey = "faraim.aim.lastText"
    static var savedMode: AIMViewMode {
        AIMViewMode(rawValue: UserDefaults.standard.string(forKey: modeKey) ?? "") ?? .text
    }

    private var hasText: Bool { lib.aimText != nil }
    private var shown: AIMViewMode { hasText ? mode : .pdf }

    private var title: String {
        switch shown {
        case .text:
            if let a = text.anchor, let para = lib.aimText?.paragraph(a) { return Self.short("\(para.id) \(para.title)") }
            if let f = text.file, let page = lib.aimText?.page(f) { return Self.short(page.title) }
            return "AIM"
        case .pdf:
            return pdf.currentHeading.isEmpty ? "AIM" : pdf.currentHeading
        }
    }

    var body: some View {
        ZStack {
            if hasText {
                ReaderWebView(controller: text, palette: model.palette, theme: model.theme)
                    .opacity(shown == .text ? 1 : 0)
                    .allowsHitTesting(shown == .text)
                    .accessibilityHidden(shown != .text)
            }
            AIMPDFView(url: lib.aimURL, controller: pdf)
                .opacity(shown == .pdf ? 1 : 0)
                .allowsHitTesting(shown == .pdf)
                .accessibilityHidden(shown != .pdf)
            if syncing {
                ProgressView("Finding your place…")
                    .padding(16).background(RoundedRectangle(cornerRadius: 12).fill(model.palette.bgElevated))
            }
        }
        .background(model.palette.bg)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { shown == .text ? text.find() : pdf.find() } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel("Find on this page")
                Button { showContents = true } label: { Image(systemName: "list.bullet.indent") }
                    .accessibilityLabel("Contents")
                    .accessibilityIdentifier("aim-contents")
            }
        }
        // Not in the bottom toolbar: the system rebuilds that whenever the title changes, and a tap on the
        // switch at that moment was dropped.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if hasText {
                Picker("View", selection: $mode) {
                    Text("Text").tag(AIMViewMode.text)
                    Text("PDF").tag(AIMViewMode.pdf)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
                .accessibilityIdentifier("aim-mode")
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(model.palette.bg)
            }
        }
        .sheet(isPresented: $showContents) {
            Group {
                if shown == .text, let index = lib.aimText {
                    AIMTextContentsSheet(index: index) { file, anchor in
                        showContents = false
                        text.load(lib.aimHTMLDir.appendingPathComponent(file), readAccess: lib.aimHTMLDir, anchor: anchor)
                    }
                } else {
                    AIMContentsSheet(url: lib.aimURL) { page in showContents = false; pdf.go(page: page) }
                }
            }
            .showsEngineBanner()
            .environmentObject(model)
        }
        .task { await open() }
        .onChange(of: mode) { old, new in
            UserDefaults.standard.set(new.rawValue, forKey: Self.modeKey)
            Task { await sync(from: old, to: new) }
        }
        .onChange(of: text.anchor) { _, a in
            guard let a, let place = Self.place(anchor: a, file: text.file, in: lib.aimText) else { return }
            UserDefaults.standard.set(place, forKey: Self.lastTextKey)
        }
        .onChange(of: text.file) { _, f in
            guard let f, let place = Self.place(opened: f, anchor: text.anchor, in: lib.aimText) else { return }
            UserDefaults.standard.set(place, forKey: Self.lastTextKey)
        }
        .onAppear {
            text.onExternalLink = { openURL($0) }
            pdf.labeler = { [weak lib] page, y in
                guard let lib, let id = lib.aimPageMap?.paragraph(atPage: page, top: y),
                      let p = lib.aimText?.paragraph(id) else { return nil }
                return Self.short("\(p.id) \(p.title)")
            }
        }
    }

    // MARK: opening and switching

    /// "chap6_section_4.html#6-4-2". The file comes from the paragraph: a page reports its first
    /// paragraph before the web view says it finished loading, so `file` can still be the last page.
    nonisolated static func place(anchor: String, file: String?, in index: AIMTextIndex?) -> String? {
        (index?.paragraph(anchor)?.file ?? file).map { "\($0)#\(anchor)" }
    }

    /// The place to save when a page finishes loading. A page with no numbered paragraphs reports no
    /// anchor, so it is the page itself. Coming back from one to the same paragraph changes no anchor,
    /// so that is saved here too. nil when the anchor is still another page's.
    nonisolated static func place(opened file: String, anchor: String?, in index: AIMTextIndex?) -> String? {
        guard let page = index?.page(file) else { return nil }
        if page.paragraphs.isEmpty { return file }
        guard let anchor, page.paragraphs.contains(where: { $0.id == anchor }) else { return nil }
        return "\(file)#\(anchor)"
    }

    private func loadText(file: String, anchor: String?, highlight: String? = nil) {
        text.load(lib.aimHTMLDir.appendingPathComponent(file), readAccess: lib.aimHTMLDir, anchor: anchor, highlight: highlight)
    }

    private func open() async {
        guard !started else { return }
        started = true
        // Read before the PDF view attaches: its first page-change would overwrite the saved place.
        let place = AIMPDFView.savedPlace
        // Let the PDF view attach before it is moved.
        await Task.yield()
        switch start {
        case .paragraph(let id, let q):
            if let para = lib.aimText?.paragraph(id) { loadText(file: para.file, anchor: id, highlight: q) }
            if shown == .pdf { await showPDF(paragraph: id, highlight: q) }
        case .page(let page, let q):
            pdf.go(page: page, highlight: q)
            if hasText, let id = await mapped()?.paragraph(atPage: page, top: .greatestFiniteMagnitude),
               let para = lib.aimText?.paragraph(id) {
                loadText(file: para.file, anchor: id)
            }
            if hasText { mode = .pdf }
        case .resume:
            if let index = lib.aimText {
                let saved = UserDefaults.standard.string(forKey: Self.lastTextKey)?.split(separator: "#", maxSplits: 1).map(String.init)
                if let saved, let file = saved.first, index.page(file) != nil {
                    loadText(file: file, anchor: saved.count > 1 ? saved[1] : nil)
                } else if let first = index.pages.first(where: { $0.file.hasPrefix("chap1_") }) ?? index.pages.first {
                    loadText(file: first.file, anchor: nil)
                }
            }
            pdf.go(page: place.page, y: place.top.map { $0 - 12 })    // `go` leaves 12 pt above a heading
        }
    }

    /// Moves the view being switched TO to the paragraph the pilot was reading in the other.
    private func sync(from old: AIMViewMode, to new: AIMViewMode) async {
        guard old != new, hasText else { return }
        switch new {
        case .pdf:
            guard let id = await text.currentAnchor(), !id.isEmpty else { return }
            await showPDF(paragraph: id, highlight: nil)
        case .text:
            guard let pos = pdf.position(), let map = await mapped(),
                  let id = map.paragraph(atPage: pos.page, top: pos.top),
                  let para = lib.aimText?.paragraph(id) else { return }
            loadText(file: para.file, anchor: id)
        }
    }

    private func showPDF(paragraph id: String, highlight: String?) async {
        guard let spot = await mapped()?.spot(id) else { return }
        pdf.go(page: spot.page, y: spot.y, highlight: highlight)
    }

    /// The paragraph ↔ page map, building it first if this edition has not been indexed yet.
    private func mapped() async -> AIMPageMap? {
        if let m = lib.aimPageMap { return m }
        syncing = true
        defer { syncing = false }
        await lib.buildAIMPageMapIfNeeded()
        return lib.aimPageMap
    }

    static func short(_ h: String) -> String {
        h.count > 40 ? String(h.prefix(38)) + "…" : h
    }
}

/// Contents of the text edition: chapter › section › paragraph.
private struct AIMTextContentsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let index: AIMTextIndex
    let onPick: (String, String?) -> Void
    @State private var filter = ""

    private struct Node: Identifiable {
        let id: String
        let label: String
        let file: String
        let anchor: String?
        var children: [Node]?
    }

    private var nodes: [Node] {
        let f = filter.trimmingCharacters(in: .whitespaces)
        if !f.isEmpty {
            let q = LibraryQuery(f)
            return index.paragraphs.filter { q.range(in: $0.label) != nil }
                .map { Node(id: $0.file + $0.id, label: $0.label, file: $0.file, anchor: $0.id) }
        }
        var chapters: [Node] = []
        var appendices: [Node] = []
        var byChapter: [String: [Node]] = [:]
        var order: [String] = []
        for page in index.pages {
            let paras = page.paragraphs.map { Node(id: page.file + $0.id, label: $0.label, file: page.file, anchor: $0.id) }
            let node = Node(id: page.file, label: page.title, file: page.file, anchor: nil, children: paras.isEmpty ? nil : paras)
            guard let ch = page.chapter else { appendices.append(node); continue }
            if byChapter[ch] == nil { order.append(ch) }
            byChapter[ch, default: []].append(node)
        }
        for ch in order {
            let kids = byChapter[ch] ?? []
            chapters.append(Node(id: ch, label: ch, file: kids.first?.file ?? "", anchor: nil, children: kids))
        }
        if !appendices.isEmpty {
            chapters.append(Node(id: "appendices", label: "Appendices", file: appendices[0].file, anchor: nil, children: appendices))
        }
        return chapters
    }

    var body: some View {
        NavigationStack {
            List(nodes, children: \.children) { n in
                Button { onPick(n.file, n.anchor) } label: {
                    Text(n.label).foregroundStyle(model.palette.text)
                }
            }
            .searchable(text: $filter, prompt: "Find a paragraph")
            .navigationTitle("AIM contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .tint(model.palette.accent)
    }
}

private struct AIMContentsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let onPick: (Int) -> Void
    @State private var nodes: [AIMOutlineNode] = []
    @State private var filter = ""

    private var shown: [AIMOutlineNode] {
        let f = filter.trimmingCharacters(in: .whitespaces)
        guard !f.isEmpty else { return nodes }
        var out: [AIMOutlineNode] = []
        func walk(_ ns: [AIMOutlineNode]) {
            for n in ns {
                if n.label.localizedCaseInsensitiveContains(f) { var x = n; x.children = nil; out.append(x) }
                walk(n.children ?? [])
            }
        }
        walk(nodes)
        return out
    }

    var body: some View {
        NavigationStack {
            List(shown, children: \.children) { n in
                Button { onPick(n.page) } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Text(n.label).foregroundStyle(model.palette.text)
                        Spacer()
                        Text(n.pageLabel).font(.dsLabelS).foregroundStyle(model.palette.textDim)
                    }
                }
            }
            .overlay { if nodes.isEmpty { ProgressView() } }
            .searchable(text: $filter, prompt: "Find a heading")
            .navigationTitle("AIM contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .task {
                let u = url
                nodes = await Task.detached { AIMDocumentCache.document(u).map(AIMOutline.tree) ?? [] }.value
            }
        }
        .tint(model.palette.accent)
    }
}

/// The AIM as a continuous PDF, with the system find bar and the last page remembered.
private struct AIMPDFView: UIViewRepresentable {
    let url: URL
    let controller: AIMReaderController

    static let lastPageKey = "faraim.aim.lastPage"
    static let lastTopKey = "faraim.aim.lastTop"

    /// The page and height down it at the top of the view when the AIM was last read.
    static var savedPlace: (page: Int, top: Double?) {
        let d = UserDefaults.standard
        return (d.integer(forKey: lastPageKey), d.object(forKey: lastTopKey) as? Double)
    }

    static func save(_ place: (page: Int, top: Double)) {
        UserDefaults.standard.set(place.page, forKey: lastPageKey)
        UserDefaults.standard.set(place.top, forKey: lastTopKey)
    }

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displayDirection = .vertical
        v.backgroundColor = .black
        v.isFindInteractionEnabled = true
        v.document = AIMDocumentCache.document(url) ?? PDFDocument(url: url)
        controller.view = v
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.pageChanged(_:)),
                                               name: .PDFViewPageChanged, object: v)
        // The title names the paragraph at the top, which changes within a page too — follow the scroll.
        if let scroll = v.subviews.compactMap({ $0 as? UIScrollView }).first {
            context.coordinator.scrollObservation = scroll.observe(\.contentOffset) { [weak v, weak coordinator = context.coordinator] _, _ in
                guard let v else { return }
                Task { @MainActor in coordinator?.scrolled(v) }
            }
        }
        return v
    }

    func updateUIView(_ v: PDFView, context: Context) {}

    static func dismantleUIView(_ v: PDFView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    final class Coordinator: NSObject {
        let controller: AIMReaderController
        var scrollObservation: NSKeyValueObservation?
        private var pendingTitle = false
        init(controller: AIMReaderController) { self.controller = controller }

        /// At most five title updates a second while scrolling.
        @MainActor func scrolled(_ v: PDFView) {
            guard !pendingTitle else { return }
            pendingTitle = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                self.pendingTitle = false
                guard let pos = self.controller.position() else { return }
                AIMPDFView.save(pos)
                if let label = self.controller.labeler?(pos.page, pos.top) { self.controller.currentHeading = label }
            }
        }

        @objc func pageChanged(_ n: Notification) {
            guard let v = n.object as? PDFView, let doc = v.document, let p = v.currentPage else { return }
            let idx = doc.index(for: p)
            Task { @MainActor in
                let pos = controller.position()
                if let pos { AIMPDFView.save(pos) }
                controller.currentHeading = pos.flatMap { controller.labeler?($0.page, $0.top) }
                    ?? AIMReaderView.short(AIMOutline.heading(for: idx, in: doc) ?? "")
            }
        }
    }
}

// MARK: - FAR reader

/// One part, grouped by subpart, with its own filter.
struct CFRPartView: View {
    @EnvironmentObject var model: AppModel
    let doc: CFRDocument
    @State private var filter = ""

    private struct Group: Identifiable { let id: String; let title: String; let sections: [CFRSection] }

    private var groups: [Group] {
        let f = filter.trimmingCharacters(in: .whitespaces)
        let q = LibraryQuery(f)
        let secs = f.isEmpty ? doc.sections : doc.sections.filter { $0.matches(q) || $0.bodyMatch(q) != nil }
        let titles = Dictionary(doc.subparts.map { ($0.letter, $0.title) }, uniquingKeysWith: { a, _ in a })
        var order: [String] = []
        var bucket: [String: [CFRSection]] = [:]
        for s in secs {
            let key: String
            if s.isAppendix { key = s.number.hasPrefix("Special") ? "~SFAR" : "~Appendix" }
            else { key = s.subpart ?? "" }
            if bucket[key] == nil { order.append(key) }
            bucket[key, default: []].append(s)
        }
        // SFARs and appendices last, whatever order the XML gave them in.
        let ordered = order.filter { !$0.hasPrefix("~") } + order.filter { $0.hasPrefix("~") }.sorted(by: >)
        return ordered.map { k in
            let t: String
            switch k {
            case "~SFAR": t = "Special Federal Aviation Regulations"
            case "~Appendix": t = "Appendices"
            case "": t = doc.heading
            default: t = titles[k] ?? "Subpart \(k)"
            }
            return Group(id: k, title: t, sections: bucket[k] ?? [])
        }
    }

    var body: some View {
        let p = model.palette
        let q = LibraryQuery(filter)
        List {
            Section {
                Text("Amended \(FARAIMView.isoDay(doc.amendedOn)) · current to \(FARAIMView.isoDay(doc.asOf))")
                    .font(.dsLabelS).foregroundStyle(p.textDim)
                if doc.isStale { Text(CFRDocument.staleNote).font(.dsLabelS).foregroundStyle(p.warn) }
            }
            ForEach(groups) { g in
                Section {
                    ForEach(g.sections) { s in
                        NavigationLink {
                            CFRSectionView(doc: doc, section: s, highlight: CFRSearch.mark(q, in: s))
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                if !s.isAppendix {
                                    Text(s.number).font(.dsDataMono).foregroundStyle(p.accent)
                                        .frame(minWidth: 64, alignment: .leading)
                                }
                                Text(s.isAppendix ? s.number + " — " + s.title : s.title)
                                    .foregroundStyle(p.text).lineLimit(3)
                            }
                        }
                        .accessibilityIdentifier("cfr-\(s.number)")
                    }
                } header: { Text(g.title).textCase(nil) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(p.bg)
        .searchable(text: $filter, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find in \(doc.part.shortLabel)")
        .navigationTitle(doc.part.shortLabel)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Link(destination: doc.part.webURL) { Image(systemName: "safari") }
                    .accessibilityLabel("Open \(doc.part.shortLabel) on eCFR")
            }
        }
    }
}

/// One section, set as the regulation is: each designated paragraph indented to its level.
struct CFRSectionView: View {
    @EnvironmentObject var model: AppModel
    let doc: CFRDocument
    let section: CFRSection
    var highlight: String? = nil
    @StateObject private var web = ReaderWebController()
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if section.html != nil { webBody } else { nativeBody }
        }
        .navigationTitle(section.isAppendix ? doc.part.shortLabel : section.label)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if section.html != nil {
                    Button { web.find() } label: { Image(systemName: "magnifyingglass") }
                        .accessibilityLabel("Find in this section")
                }
                ShareLink(item: doc.sharedText(section)) { Image(systemName: "square.and.arrow.up") }
                if !section.isAppendix {
                    Link(destination: doc.part.webURL(section: section.number)) { Image(systemName: "safari") }
                        .accessibilityLabel("Open on eCFR")
                }
            }
        }
    }

    /// The section as eCFR sets it — tables with their spanning cells, figures — in the reader.
    private var webBody: some View {
        ReaderWebView(controller: web, palette: model.palette, theme: model.theme)
            .background(model.palette.bg)
            .ignoresSafeArea(edges: .bottom)
            .onAppear {
                web.onExternalLink = { openURL($0) }
                let lib = FARAIMLibrary.shared
                let file = lib.dir.appendingPathComponent(viewFileName)
                try? pageHTML.write(to: file, atomically: true, encoding: .utf8)
                web.load(file, readAccess: lib.dir, highlight: highlight)
            }
            .onDisappear {
                try? FileManager.default.removeItem(at: FARAIMLibrary.shared.dir.appendingPathComponent(viewFileName))
            }
    }

    /// A page next to `cfr-graphics/`, so figure paths resolve. One per section, removed on leaving.
    private var viewFileName: String {
        "_view-\(doc.part.id)-" + section.number.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined() + ".html"
    }

    private var pageHTML: String {
        let e = AIMHTML.escape
        return """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1"></head><body>
        <div class="doc-label">\(e(section.isAppendix ? doc.part.citation : section.label))</div>
        <h2 class="doc-title">\(e(section.isAppendix ? section.number + " — " + section.title : section.title))</h2>
        \(doc.isStale ? "<div class=\"note\">\(e(CFRDocument.staleNote))</div>" : "")
        \(section.html ?? "")
        <p class="doc-footer">\(e(doc.part.citation)) · amended \(e(FARAIMView.isoDay(doc.amendedOn))) · eCFR current to \(e(FARAIMView.isoDay(doc.asOf)))</p>
        </body></html>
        """
    }

    /// Parts stored before sections carried HTML.
    @ViewBuilder private var nativeBody: some View {
        let p = model.palette
        let levels = CFRIndent.levels(section.paragraphs)
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(section.label).font(.dsDataMonoL).foregroundStyle(p.accent)
                Text(section.title).font(.dsDisplayM).foregroundStyle(p.text)
                    .fixedSize(horizontal: false, vertical: true)
                if doc.isStale { Text(CFRDocument.staleNote).font(.dsLabelS).foregroundStyle(p.warn) }
                Divider().overlay(p.hairline)
                ForEach(blocks) { b in
                    switch b.kind {
                    case .text(let i):
                        let para = section.paragraphs[i]
                        Text(attributed(para))
                            .font(.body)
                            .foregroundStyle(p.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, CGFloat(max(levels[i] - 1, 0)) * 18)
                    case .table(let rows):
                        table(rows)
                    }
                }
                Text("\(doc.part.citation) · amended \(FARAIMView.isoDay(doc.amendedOn)) · eCFR current to \(FARAIMView.isoDay(doc.asOf))")
                    .font(.dsLabelS).foregroundStyle(p.textDim).padding(.top, 8)
            }
            .textSelection(.enabled)
            .padding()
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(p.bg)
    }

    private struct Block: Identifiable {
        enum Kind { case text(Int), table([[String]]) }
        let id: Int
        let kind: Kind
    }

    /// Prose paragraphs one by one; consecutive table rows gathered into one table.
    private var blocks: [Block] {
        var out: [Block] = []
        var rows: [[String]] = []
        func flush(_ at: Int) { if !rows.isEmpty { out.append(Block(id: at, kind: .table(rows))); rows = [] } }
        for (i, para) in section.paragraphs.enumerated() {
            if CFRSection.isTableRow(para) { rows.append(CFRSection.cells(para)) }
            else { flush(-i - 1); out.append(Block(id: i, kind: .text(i))) }
        }
        flush(-section.paragraphs.count - 1)
        return out
    }

    /// A regulation table as a grid. The first row is the header (eCFR tables lead with TH cells);
    /// a row whose first cell is empty continues the row above, so it draws no rule above it.
    private func table(_ rows: [[String]]) -> some View {
        let p = model.palette
        let cols = rows.map(\.count).max() ?? 1
        return Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { r, row in
                if r > 0, !(row.first ?? "").isEmpty { Divider().overlay(p.hairline) }
                GridRow {
                    ForEach(0..<cols, id: \.self) { c in
                        Text(c < row.count ? row[c] : "")
                            .font(r == 0 ? .dsLabelBold : .callout)
                            .foregroundStyle(r == 0 ? p.textDim : p.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(p.surface))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.border, lineWidth: 1))
    }

    /// Bolds the paragraph designator and marks the search term, if any.
    private func attributed(_ para: String) -> AttributedString {
        var a = AttributedString(para)
        if let d = CFRIndent.designator(para), let r = a.range(of: "(\(d))") { a[r].font = .body.bold() }
        if let q = highlight?.trimmingCharacters(in: .whitespaces), q.count >= 2 {
            var search = a.startIndex..<a.endIndex
            while let r = a[search].range(of: q, options: .caseInsensitive) {
                a[r].backgroundColor = model.palette.accentMuted
                a[r].font = .body.bold()
                search = r.upperBound..<a.endIndex
            }
        }
        return a
    }
}
