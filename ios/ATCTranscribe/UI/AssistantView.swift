import SwiftUI

/// "Ask" as a sheet with its own navigation — how the Plates tab opens it.
struct AssistantSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AssistantView()
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
        .tint(model.palette.accent)
    }
}

/// Ask a question, get the FAR/AIM passages that answer it — on the device, with no signal.
///
/// PHASE 1 IS RETRIEVAL ONLY, ON PURPOSE. The passages are the source of truth an answer has to rest
/// on; showing them first, each opening the reader at the exact paragraph, is useful on its own and
/// is what every later, model-written answer will cite. Nothing here paraphrases a rule.
struct AssistantView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var lib = FARAIMLibrary.shared
    @ObservedObject private var store = ReferenceIndexStore.shared
    @ObservedObject private var entitlements = EntitlementStore.shared
    @State private var question = ""
    @State private var asked: String?
    @State private var hits: [ReferenceHit] = []
    @State private var searching = false
    @FocusState private var focused: Bool

    static let suggestions = [
        "Lost comms in IMC — what do I fly?",
        "VFR fuel reserve at night",
        "Am I current to carry passengers?",
        "Class C entry requirements",
        "When is supplemental oxygen required?",
        "What does a flashing red light gun signal mean?",
    ]

    var body: some View {
        let p = model.palette
        List {
            if !entitlements.can(.pilotAssistant) {
                Section {
                    Label("Ask is included in \(Capability.pilotAssistant.minimumTier?.label ?? "Pro").", systemImage: "lock")
                        .foregroundStyle(p.textDim)
                }
            } else if !lib.hasAnything {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Ask answers from the FAR/AIM stored on this device.").foregroundStyle(p.text)
                        Text("Download the AIM and the FAR parts you fly under first.").font(.dsLabel).foregroundStyle(p.textDim)
                        NavigationLink("Open FAR/AIM downloads") { FARAIMView() }
                    }
                }
            } else {
                questionSection
                if let asked { resultsSection(asked) } else { suggestionsSection }
            }
            disclaimerSection
        }
        .scrollContentBackground(.hidden)
        .background(p.bg)
        .navigationTitle("Ask")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if asked == nil { focused = true } }
        .accessibilityIdentifier("assistant")
    }

    // MARK: sections

    private var questionSection: some View {
        Section {
            HStack(alignment: .top) {
                TextField("Ask about the FARs or AIM", text: $question, axis: .vertical)
                    .lineLimit(1...4)
                    .submitLabel(.search)
                    .focused($focused)
                    .onSubmit { ask(question) }
                    .accessibilityIdentifier("assistant-question")
                if searching || store.building { ProgressView() }
                else if !question.isEmpty {
                    Button { ask(question) } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.plainHaptic).foregroundStyle(model.palette.accent)
                        .accessibilityLabel("Ask")
                }
            }
        } footer: {
            if store.building { Text("Indexing the FAR/AIM on this device…") }
        }
    }

    private var suggestionsSection: some View {
        Section("Try") {
            ForEach(Self.suggestions, id: \.self) { s in
                Button { question = s; ask(s) } label: {
                    Label(s, systemImage: "text.bubble").foregroundStyle(model.palette.text)
                }
            }
        }
    }

    @ViewBuilder private func resultsSection(_ q: String) -> some View {
        let p = model.palette
        Section {
            if hits.isEmpty && !searching {
                Text("Nothing in the FAR/AIM on this device matches that. Try the words the rule would use, or download more parts.")
                    .foregroundStyle(p.textDim)
            }
            ForEach(Array(hits.enumerated()), id: \.element.chunk.id) { i, h in
                NavigationLink { destination(h.chunk.target) } label: {
                    PassageRow(hit: h, terms: ReferenceQuery(q).terms, palette: p)
                }
                .accessibilityIdentifier("assistant-hit-\(i)")
            }
        } header: {
            Text("From the FAR/AIM · \(q)").textCase(nil).lineLimit(2)
        } footer: {
            Text("Passages are found by matching words, not meaning — if these miss, try the words the rule would use. Tap one to read it in full.")
        }
    }

    private var disclaimerSection: some View {
        Section {
            EmptyView()
        } footer: {
            Text("Reference aid, not an official interpretation. Verify before acting.")
        }
    }

    // MARK: actions

    private func ask(_ q: String) {
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        focused = false
        asked = text
        searching = true
        Task {
            let found: [ReferenceHit]
            if let index = await store.index() {
                found = await Task.detached(priority: .userInitiated) { index.search(text, limit: 6) }.value
            } else {
                found = []
            }
            hits = found
            searching = false
        }
    }

    @ViewBuilder private func destination(_ t: ReferenceTarget) -> some View {
        switch t {
        case .aim(let id):
            AIMReaderView(start: .paragraph(id, highlight: nil))
        case .far(let partID, let number):
            if let doc = lib.parts[partID], let section = doc.sections.first(where: { $0.number == number }) {
                CFRSectionView(doc: doc, section: section)
            } else {
                Text("That part is no longer on this device.").foregroundStyle(model.palette.textDim)
            }
        }
    }
}

/// One passage: its citation, title, and the stretch of text around the first matching word.
private struct PassageRow: View {
    let hit: ReferenceHit
    let terms: [String]
    let palette: Palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // No "best match" badge: keyword rank is not confidence, and a badge on a weak hit would
            // claim more than the search knows.
            Text(hit.chunk.citation).font(.dsDataMono).foregroundStyle(palette.accent)
            Text(hit.chunk.title).font(.body.weight(.semibold)).foregroundStyle(palette.text).lineLimit(2)
            Text(snippet).font(.dsLabel).foregroundStyle(palette.textDim).lineLimit(4)
        }
        .padding(.vertical, 2)
    }

    /// The text from just before the first query word, so the row shows why it matched.
    private var snippet: AttributedString {
        let text = hit.chunk.text.replacingOccurrences(of: "\n", with: " ")
        let lower = text.lowercased()
        let first = terms.compactMap { t in lower.range(of: t.lowercased()) }.min { $0.lowerBound < $1.lowerBound }
        var start = text.startIndex
        if let r = first, let s = text.index(r.lowerBound, offsetBy: -70, limitedBy: text.startIndex) { start = s }
        let window = (start > text.startIndex ? "…" : "") + String(text[start...].prefix(320))
        var a = AttributedString(window)
        for t in terms where t.count > 2 {
            var range = a.startIndex..<a.endIndex
            while let r = a[range].range(of: t, options: .caseInsensitive) {
                a[r].foregroundColor = palette.text
                a[r].font = .dsLabelBold
                range = r.upperBound..<a.endIndex
            }
        }
        return a
    }
}
