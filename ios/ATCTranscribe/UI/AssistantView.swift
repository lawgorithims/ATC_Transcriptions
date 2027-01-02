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
        .showsEngineBanner()
        .tint(model.palette.accent)
    }
}

/// Ask a question, get the FAR/AIM passages that answer it — on the device, with no signal.
///
/// The passages are the source of truth an answer has to rest on; they are always shown, each opening
/// the reader at the exact paragraph. When Apple's on-device model is available, the sentences it picks
/// stream in below them, exactly as published, each with its citation (`PilotAssistant.judge`).
/// Labelled beta: in the held-out eval about a third of answers rested on the wrong rule.
struct AssistantView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var lib = FARAIMLibrary.shared
    @ObservedObject private var store = ReferenceIndexStore.shared
    @ObservedObject private var entitlements = EntitlementStore.shared
    @StateObject private var assistant = PilotAssistant()
    @State private var question = ""
    @State private var asked: String?
    @State private var showFacts = false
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
            } else if !lib.hasSearchableText {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Ask answers from the FAR/AIM stored on this device.").foregroundStyle(p.text)
                        Text(lib.aim == nil ? "Download the AIM and the FAR parts you fly under first."
                                            : "Only the AIM PDF is on this device, and Ask cannot search it. Add the AIM text edition or the FAR parts you fly under.").font(.dsLabel).foregroundStyle(p.textDim)
                        NavigationLink("Open FAR/AIM downloads") { FARAIMView() }
                    }
                }
            } else {
                questionSection
                if let asked {
                    // The rules first, and they stay put: the model's second opinion arrives below them.
                    resultsSection(asked)
                    if searching || !assistant.passages.isEmpty { answerSection }
                } else {
                    suggestionsSection
                }
            }
            disclaimerSection
        }
        .scrollContentBackground(.hidden)
        .background(p.bg)
        .navigationTitle("Ask")
        .toolbar { ToolbarItem(placement: .principal) { HStack(spacing: 6) { Text("Ask").font(.headline); BetaBadge(palette: p) } } }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if asked == nil { focused = true }
            if entitlements.can(.pilotAssistant) && lib.hasSearchableText { assistant.warmUp() }
        }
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
            else if asked == nil {
                Text("Beta: an on-device model picks the sentences that answer you, and can pick the wrong rule. Each is labelled with the rule it comes from.")
            }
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
        let hits = assistant.passages
        let stale = hits.contains { lib.isStale($0.chunk.target) }
        Section {
            if stale { staleLabel }
            if hits.isEmpty && !searching {
                Text("Nothing in the FAR/AIM on this device matches that. Try the words the rule would use, or download more parts.")
                    .foregroundStyle(p.textDim)
            }
            ForEach(Array(hits.enumerated()), id: \.element.chunk.id) { i, h in
                NavigationLink { destination(h.chunk.target) } label: {
                    PassageRow(hit: h, query: ReferenceQuery(q), palette: p)
                }
                .accessibilityIdentifier("assistant-hit-\(i)")
            }
        } header: {
            Text("From the FAR/AIM · \(q)").textCase(nil).lineLimit(2)
        } footer: {
            Text("Each shows its closest-matching sentence, \(stale ? "as stored on this device" : "exactly as published"). Found by matching words, not meaning — if these miss, try the words the rule would use. Tap one to read it in full.")
        }
    }

    /// Some of the FAR text shown was stored by an older version of the app.
    private var staleLabel: some View {
        Label("Some of these FAR passages were stored by an older version of the app. Fractions and tables can be wrong. Install the update in FAR/AIM to correct them.",
              systemImage: "exclamationmark.triangle")
            .font(.dsLabel).foregroundStyle(model.palette.warn)
            .accessibilityIdentifier("assistant-stale")
    }

    private var disclaimerSection: some View {
        Section {
            EmptyView()
        } footer: {
            Text("Reference aid, not an official interpretation. Verify before acting.")
        }
    }

    // MARK: actions

    private var searching: Bool { assistant.stage != .done }

    private func ask(_ q: String) {
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        focused = false
        asked = text
        showFacts = false
        assistant.ask(text, model: model)
    }

    // MARK: answer

    @ViewBuilder private var answerSection: some View {
        let p = model.palette
        switch assistant.stage {
        case .searching:
            Section { HStack(spacing: 10) { ProgressView(); Text("Searching the FAR/AIM…").foregroundStyle(p.textDim) } }
        case .reading(let n):
            if let partial = assistant.streaming {
                answerCard(outcome: partial, context: .empty, footer: nil, writing: true)
            } else {
                Section { HStack(spacing: 10) { ProgressView(); Text("On-device model reading the top \(n)…").foregroundStyle(p.textDim) } }
            }
        case .done:
            if let r = assistant.result {
                answerCard(outcome: r.outcome, context: r.context, footer: footer(r), writing: false)
            }
        }
    }

    private func footer(_ r: AssistantResult) -> String? {
        guard let e = r.engine, case .answered(_, let quotes, _) = r.outcome else { return nil }
        let stale = quotes.contains { lib.isStale($0.source.target) }
        let first = assistant.firstQuoteSeconds.map { "First quote \(String(format: "%.0f", $0)) s, done " } ?? ""
        return "Sentences chosen by the \(e) from the FAR/AIM on this device, shown \(stale ? "as stored" : "exactly as published"). Check the citation is the rule you asked about. \(first)\(String(format: "%.0f", r.seconds)) s."
    }

    @ViewBuilder private func answerCard(outcome: AssistantResult.Outcome, context: CockpitContext,
                                         footer: String?, writing: Bool) -> some View {
        let p = model.palette
        Section {
            switch outcome {
            case .answered(let summary, let quotes, let flags):
                if quotes.contains(where: { lib.isStale($0.source.target) }) { staleLabel }
                ForEach(quotes) { q in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("“\(q.text)”").font(.body).foregroundStyle(p.text).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 10)
                            .overlay(alignment: .leading) { Rectangle().fill(p.accent).frame(width: 3) }
                        NavigationLink { destination(q.source.target) } label: {
                            Text(q.source.citation).font(.dsLabelBold).foregroundStyle(p.accent)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(Capsule().fill(p.accentMuted))
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens the passage")
                    }
                    .padding(.vertical, 2)
                    .accessibilityIdentifier("assistant-quote")
                }
                if writing {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Still reading…").font(.dsLabel).foregroundStyle(p.textDim) }
                }
                // The model's own words come LAST and are labelled as such: in the held-out eval about
                // a third of picks were real sentences from the wrong rule, and a confident summary of
                // the wrong rule is the thing a pilot must not read first.
                if let summary {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Model's summary — check it against the quotes").font(.dsLabelSBold).foregroundStyle(p.textDim)
                        Text(summary).font(.dsLabel).foregroundStyle(p.textDim).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("assistant-summary")
                }
                ForEach(flags, id: \.self) { f in
                    Label(f, systemImage: "exclamationmark.triangle").font(.dsLabel).foregroundStyle(p.warn)
                }
            case .notCovered:
                Label("The FAR/AIM passages on this device don't answer that. The closest ones are above.",
                      systemImage: "questionmark.circle").foregroundStyle(p.textDim)
            case .passagesOnly(let why):
                Label(why, systemImage: "info.circle").font(.dsLabel).foregroundStyle(p.textDim)
            }
            if !context.facts.isEmpty, case .answered = outcome {
                DisclosureGroup(isExpanded: $showFacts) {
                    ForEach(context.facts) { f in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(f.label).font(.dsLabelSBold).foregroundStyle(p.textDim)
                            Text(f.value).font(.dsLabel).foregroundStyle(p.text)
                        }
                    }
                } label: {
                    Text("Cockpit facts it was given").font(.dsLabel).foregroundStyle(p.textDim)
                }
            }
        } header: {
            if case .answered = outcome {
                HStack(spacing: 6) { Text("Sentences the model picked").textCase(nil); BetaBadge(palette: p) }
            }
        } footer: {
            if let footer { Text(footer) }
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

/// "BETA" in a small capsule: beside the Ask title and its answers, and on the engine sound card.
struct BetaBadge: View {
    let palette: Palette
    var body: some View {
        Text("BETA").font(.dsLabelSBold).lineLimit(1).fixedSize().foregroundStyle(palette.warn)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .overlay(Capsule().stroke(palette.warn, lineWidth: 1))
            .accessibilityLabel("Beta")
    }
}

/// One passage: its citation, title, and the stretch of text around the first matching word.
private struct PassageRow: View {
    let hit: ReferenceHit
    let query: ReferenceQuery
    let palette: Palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // No "best match" badge: keyword rank is not confidence, and a badge on a weak hit would
            // claim more than the search knows.
            Text(hit.chunk.citation).font(.dsDataMono).foregroundStyle(palette.accent)
            Text(hit.chunk.title).font(.body.weight(.semibold)).foregroundStyle(palette.text).lineLimit(2)
            Text(snippet).font(.callout).foregroundStyle(palette.text.opacity(0.85)).lineLimit(12)
        }
        .padding(.vertical, 2)
    }

    /// The passage's sentence that best matches the question, whole, with the matching words picked out.
    private var snippet: AttributedString {
        var a = AttributedString((ReferenceHighlight.best(in: hit.chunk, for: query) ?? String(hit.chunk.text.prefix(320)))
            .replacingOccurrences(of: "\n", with: " "))
        for t in query.terms where t.count > 2 {
            var range = a.startIndex..<a.endIndex
            while let r = a[range].range(of: t, options: .caseInsensitive) {
                a[r].foregroundColor = palette.accent
                a[r].font = .callout.bold()
                range = r.upperBound..<a.endIndex
            }
        }
        return a
    }
}
