import Foundation

/// The pilot assistant: search → model PICKS numbered sentences from
/// the passages → the app shows those sentences, exactly as the FAR/AIM has them.
///
/// WHY QUOTES, NOT A FREE ANSWER. Measured on Apple's on-device model (2026-11-16): asked "my radio
/// died in the clouds, what route do I fly", a free-form answer with real, correctly formatted
/// citations told the pilot to "request a contact approach" — a real passage, misread. Checking that
/// citations exist cannot catch that. Showing the rule's own sentences can: the pilot reads the FAR/AIM's
/// words, and the model cannot put words in its mouth.
///
/// WHY PICK, NOT COPY. Measured on the 25 held-out questions (2026-11-16): asking the model to COPY
/// quotes took median 27 s / p90 75 s, cut answers off at the output cap, and 13 of 50 copied quotes
/// were altered. Asking it to PICK sentence numbers gave the same accuracy (12 answers on the expected
/// rule) at median 19 s / p90 25 s, with every quote exact by construction.
///
/// WHAT IT STILL GETS WRONG. In about a third of shown answers the model picked real sentences from the
/// WRONG rule (61.109 for night currency instead of 61.57). Every quote is labelled with its citation so
/// the pilot can see that, and the model's one-line summary is shown last and marked as the model's.
///
/// WHY NO WRITTEN EXPLANATION. Tried 2026-11-18: asked for two to four plain-language lines, each naming
/// the sentences it came from, the model mostly copied the sentences back, once attached a Part 61
/// sentence to a 14 CFR 1.1 definition, cost ~9 s more (median 28.5 s) and found the expected rule less
/// often (10 vs 12 of 25). Plain-language answers belong in reviewed answer cards, or a stronger model.
///
/// SPEED. The answer a pilot waits for is the SEARCH: the best sentence of each passage, on screen at
/// once (`ReferenceHighlight`). The model is a second opinion that arrives below. Measured 2026-12-29, it
/// takes 7–14 s to produce its first token even for an empty prompt, so it gets one call, not two: the
/// separate "reword the question" call found the rule for one question more in 25 and doubled the wait.
/// Pilot wording is handled by `ReferenceSynonyms` instead.
///
/// THE SAFETY CONTRACT, enforced in code (`judge`), not hoped for in a prompt:
/// 1. Something is shown only if the model picked at least one real sentence. Picks that don't exist
///    are dropped and the pilot is told.
/// 2. The one-line summary is shown only if every figure in it appears in a verified quote or in the
///    cockpit facts. Otherwise the summary is dropped and only the quotes are shown. While the answer is
///    still streaming no summary is shown at all.
/// 3. If the model says the passages don't answer the question, the pilot is told so — no answer.
/// 4. The passages are always on screen, from the moment the search returns.

// MARK: - Engine interface

struct AnswerRequest: Sendable {
    let question: String
    let passages: [ReferenceChunk]
    let context: CockpitContext
    /// The passages' sentences, numbered from 1, as the model sees them.
    let sentences: [NumberedSentence]

    init(question: String, passages: [ReferenceChunk], context: CockpitContext) {
        self.question = question
        self.passages = passages
        self.context = context
        self.sentences = AssistantPrompt.number(passages)
    }
}

struct NumberedSentence: Sendable, Equatable {
    let number: Int
    let source: ReferenceChunk
    let text: String
}

/// What an engine returns before verification.
struct EngineAnswer: Sendable, Equatable {
    var answerable: Bool
    var summary: String
    /// Sentence numbers from `AnswerRequest.sentences`.
    var sentences: [Int]
}

protocol AnswerEngine: Sendable {
    /// Shown under the answer: "Apple on-device model".
    var displayName: String { get }
    /// `partial` receives the answer as it is written — sentence numbers first. Called on any thread.
    func answer(_ request: AnswerRequest, partial: @escaping @Sendable (EngineAnswer) -> Void) async throws -> EngineAnswer
    /// Loads the model ahead of the first question, when the pilot opens Ask. Optional.
    func warmUp()
}

extension AnswerEngine {
    func answer(_ request: AnswerRequest) async throws -> EngineAnswer { try await answer(request, partial: { _ in }) }
    func warmUp() {}
}

enum AssistantError: LocalizedError, Equatable {
    case timedOut
    case declined           // the model's own safety layer refused
    case tooLong
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .timedOut: return "The on-device model took too long."
        case .declined: return "The on-device model declined this question."
        case .tooLong: return "The passages were too long for the on-device model."
        case .failed(let m): return m
        }
    }
}

// MARK: - Prompts

enum AssistantPrompt {
    static let answerInstructions = """
    You help a pilot find what the FAA regulations and the AIM say. Use ONLY the numbered sentences given. \
    Pick the numbers of the one to three sentences that directly answer the question. If none do, set \
    answerable to false. The summary may use only what the picked sentences and the cockpit facts say. \
    Never calculate or add figures.
    """

    /// Sentences per passage and characters per sentence the model is shown — sized so five passages
    /// plus instructions and the answer fit the on-device model's 4,096-token context.
    static let maxSentencesPerPassage = 10
    static let maxSentenceChars = 300
    static let maxPromptChars = 6_000

    /// Splits passages into sentences and numbers them across the whole request.
    static func number(_ passages: [ReferenceChunk]) -> [NumberedSentence] {
        var out: [NumberedSentence] = []
        for p in passages {
            for t in sentences(p.text).prefix(maxSentencesPerPassage) {
                out.append(NumberedSentence(number: out.count + 1, source: p, text: t))
            }
        }
        return out
    }

    /// The sentences of a passage worth quoting on their own.
    static func sentences(_ text: String) -> [String] {
        var sents: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { sub, _, _, _ in
            // Five words or more: a paragraph heading like "(c) IFR conditions." splits off as its own
            // "sentence" and is meaningless quoted alone — the citation label already carries it.
            if let t = sub?.trimmingCharacters(in: .whitespacesAndNewlines),
               t.split(whereSeparator: { $0.isWhitespace }).count >= 5 { sents.append(t) }
        }
        return sents
    }

    static func prompt(_ r: AnswerRequest) -> String {
        var out = "QUESTION: \(r.question)\n\nSENTENCES:\n"
        let facts = r.context.promptBlock
        let budget = maxPromptChars - facts.count - 120
        var current: String?
        for s in r.sentences {
            var block = ""
            if s.source.id != current { block += "\n[\(s.source.citation)] \(s.source.title)\n"; current = s.source.id }
            block += "\(s.number). \(s.text.prefix(maxSentenceChars))\n"
            guard out.count + block.count <= budget else { break }
            out += block
        }
        out += "\nCOCKPIT FACTS (from the app; may be quoted in the summary, never computed from):\n"
            + (facts.isEmpty ? "- none" : facts) + "\n"
        return out
    }

    /// A passage as text — for tools and tests.
    static func passage(_ c: ReferenceChunk, limit: Int = 800) -> String {
        let body = c.text.count > limit ? String(c.text.prefix(limit)) + " …" : c.text
        return "[\(c.citation)] \(c.title)\n\(body)\n\n"
    }
}

// MARK: - Verification

enum CitationVerifier {
    /// "14 CFR 91.185(c)" → "91.185"; "AIM 6-4-2" / "AIM 6−4−2" → "6-4-2"; nil if no citation inside.
    static func key(_ s: String) -> String? {
        let t = dashes(s)
        if let r = t.range(of: #"\b\d{1,2}-\d{1,2}-\d{1,3}\b"#, options: .regularExpression) { return String(t[r]) }
        if let r = t.range(of: #"\b\d{1,3}\.\d{1,4}\b"#, options: .regularExpression) { return String(t[r]) }
        return nil
    }

    static func dashes(_ s: String) -> String {
        s.replacingOccurrences(of: #"[\x{2212}\x{2013}\x{2014}\x{2010}\x{2011}]"#, with: "-", options: .regularExpression)
    }

    /// Figures in a line the model wrote ("45 minutes", "1,000 feet", "3 statute miles") that appear in none of
    /// `support` — its figures must come from its sentences or the cockpit facts. Citation
    /// numbers ("91.185", "6-4-2") are not figures.
    static func unsupportedFigures(in text: String, support: String) -> [String] {
        let supportDigits = Set(figures(in: withoutCitations(support)))
        var seen = Set<String>()
        return figures(in: withoutCitations(text)).filter { !supportDigits.contains($0) && seen.insert($0).inserted }
    }

    /// Removes citation numbers so they aren't mistaken for figures: AIM paragraphs ("6-4-2") and
    /// sections of parts this app indexes ("91.185", "61.57(a)"). "121.5" and "29.92" stay — part 121
    /// and part 29 aren't indexed, so those are a frequency and an altimeter setting.
    static func withoutCitations(_ s: String) -> String {
        var t = dashes(s).replacingOccurrences(of: #"\b\d{1,2}-\d{1,2}-\d{1,3}\b"#, with: " ", options: .regularExpression)
        let re = try! NSRegularExpression(pattern: #"\b(\d{1,3})\.\d{1,4}\b"#)
        let ns = t as NSString
        for m in re.matches(in: t, range: NSRange(location: 0, length: ns.length)).reversed() {
            if let part = Int(ns.substring(with: m.range(at: 1))), indexedParts.contains(part) {
                t = (t as NSString).replacingCharacters(in: m.range, with: " ")
            }
        }
        return t
    }

    static let indexedParts: Set<Int> = Set(RegulationPart.catalog.compactMap { Int($0.part) })

    /// Digit runs with grouping commas removed: "1,000" → "1000", "29.92" → "29.92".
    static func figures(in s: String) -> [String] {
        // Paragraph designators — "(1)", "(c)(2)", "(ii)" — are list markers, not figures.
        let s = s.replacingOccurrences(of: #"\(\d{1,2}\)"#, with: " ", options: .regularExpression)
        let re = try! NSRegularExpression(pattern: #"\d[\d,]*(?:\.\d+)?"#)
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range).replacingOccurrences(of: ",", with: "") }
            .map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
    }
}

// MARK: - Result

struct VerifiedQuote: Sendable, Equatable, Identifiable {
    let source: ReferenceChunk
    let text: String
    var id: String { source.id + "|" + text }
}

struct AssistantResult: Sendable {
    enum Outcome: Sendable, Equatable {
        /// Sentences from the FAR/AIM the model picked, exactly as published, and its summary when
        /// every figure in it checked out. `flags` are honest caveats shown with it.
        case answered(summary: String?, quotes: [VerifiedQuote], flags: [String])
        /// The model looked and the passages don't cover it.
        case notCovered
        /// No model ran, or its output didn't verify — the passages alone. `why` says which.
        case passagesOnly(why: String)
    }

    let question: String
    let passages: [ReferenceHit]
    let context: CockpitContext
    let outcome: Outcome
    let engine: String?
    let seconds: Double
}

// MARK: - Pipeline

@MainActor
final class PilotAssistant: ObservableObject {
    enum Stage: Equatable { case searching, reading(Int), done }

    @Published private(set) var stage: Stage = .done
    @Published private(set) var result: AssistantResult?
    /// The passages for the current question, published as soon as each search returns — the pilot
    /// can start reading the rule while the model is still working.
    @Published private(set) var passages: [ReferenceHit] = []
    /// The model's picks while it is still writing — verified quotes, no summary. nil before the
    /// first pick and once `result` is set.
    @Published private(set) var streaming: AssistantResult.Outcome?
    /// Seconds from asking to the first quote on screen, for the footer and the eval.
    @Published private(set) var firstQuoteSeconds: Double?

    /// Tests inject an engine; the app picks one per question (`AnswerEngines.current`).
    var engineOverride: (() -> (AnswerEngine?, String?))?
    static let answerTimeout: TimeInterval = 30
    /// Passages the model reads: the ones the pilot sees first.
    static let passagesForModel = 3

    private var task: Task<Void, Never>?
    /// Bumped per question, so a streamed pick from a question the pilot has moved on from is dropped.
    private var generation = 0

    func ask(_ question: String, model: AppModel, index: ReferenceIndexStore? = nil) {
        let store = index ?? .shared
        let context = CockpitContext.snapshot(model: model)
        let hot = model.thermalSerious || ProcessInfo.processInfo.isLowPowerModeEnabled
        ask(question, context: context, hot: hot, store: store)
    }

    func ask(_ question: String, context: CockpitContext, hot: Bool, store: ReferenceIndexStore) {
        task?.cancel()
        generation += 1
        let gen = generation
        let started = Date()
        stage = .searching
        result = nil
        passages = []
        streaming = nil
        firstQuoteSeconds = nil
        task = Task {
            let index = await store.index()
            let hits = await Self.search(index, question)
            guard !Task.isCancelled else { return }
            passages = hits
            // Nothing for a model to read, so don't ask it.
            guard !hits.isEmpty else { finish(question, hits, context, .notCovered, nil, started); return }

            let (engine, unavailable) = hot ? (nil, "The device is hot or in Low Power Mode, so the model is paused.")
                                            : (engineOverride?() ?? AnswerEngines.current(index: index))
            guard let engine else {
                finish(question, hits, context, .passagesOnly(why: unavailable ?? "No on-device model is available."), nil, started)
                return
            }

            // Pick sentences, streamed: each quote shows as soon as its number is written.
            let forModel = Array(hits.prefix(Self.passagesForModel))
            stage = .reading(forModel.count)
            let request = AnswerRequest(question: question, passages: forModel.map(\.chunk), context: context)
            do {
                let raw = try await Self.withTimeout(Self.answerTimeout) {
                    try await engine.answer(request) { partial in
                        let outcome = Self.judge(partial, request: request, final: false)
                        guard case .answered = outcome else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == gen, self.result == nil, self.streaming != outcome else { return }
                            if self.firstQuoteSeconds == nil { self.firstQuoteSeconds = Date().timeIntervalSince(started) }
                            self.streaming = outcome
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                finish(question, hits, context, Self.judge(raw, request: request), engine.displayName, started)
                engine.warmUp()    // ready for the follow-up question
            } catch {
                guard !Task.isCancelled else { return }
                let why = (error as? AssistantError)?.errorDescription ?? error.localizedDescription
                finish(question, hits, context, .passagesOnly(why: why + " Showing the passages instead."), engine.displayName, started)
            }
        }
    }

    func cancel() { task?.cancel(); stage = .done }

    /// Loads the model while the pilot is still typing, so the first question doesn't pay for it.
    func warmUp() {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        let (engine, _) = engineOverride?() ?? AnswerEngines.current(index: nil)
        engine?.warmUp()
    }

    nonisolated private static func search(_ index: ReferenceIndex?, _ q: String) async -> [ReferenceHit] {
        guard let index else { return [] }
        return await Task.detached(priority: .userInitiated) { index.search(q, limit: 6) }.value
    }

    /// Applies the safety contract to a raw engine answer. Pure, so it is tested directly.
    /// `final: false` is a streamed answer still being written: its summary is never shown.
    nonisolated static func judge(_ raw: EngineAnswer, request: AnswerRequest, final: Bool = true) -> AssistantResult.Outcome {
        guard raw.answerable else { return .notCovered }
        var quotes: [VerifiedQuote] = []
        var bogus = 0
        var seen = Set<Int>()
        for n in raw.sentences where seen.insert(n).inserted {
            guard let s = request.sentences.first(where: { $0.number == n }) else { bogus += 1; continue }
            quotes.append(VerifiedQuote(source: s.source, text: s.text))
        }
        guard !quotes.isEmpty else {
            return .passagesOnly(why: "The model didn't point to a sentence in the passages, so nothing it wrote is shown.")
        }
        var flags: [String] = []
        if bogus > 0 {
            flags.append("The model pointed to \(bogus) sentence\(bogus == 1 ? "" : "s") that \(bogus == 1 ? "doesn't" : "don't") exist; \(bogus == 1 ? "it was" : "they were") ignored.")
        }
        var summary: String? = final ? raw.summary.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if summary?.isEmpty ?? true { summary = nil }
        if let s = summary {
            let support = quotes.map(\.text).joined(separator: " ") + " " + request.context.promptBlock
            let bad = CitationVerifier.unsupportedFigures(in: s, support: support)
            if !bad.isEmpty {
                summary = nil
                flags.append("The model's summary used a figure (\(bad.joined(separator: ", "))) that isn't in these sentences, so it isn't shown.")
            }
        }
        return .answered(summary: summary, quotes: quotes, flags: flags)
    }

    private func finish(_ q: String, _ hits: [ReferenceHit], _ ctx: CockpitContext, _ outcome: AssistantResult.Outcome,
                        _ engine: String?, _ started: Date) {
        result = AssistantResult(question: q, passages: hits, context: ctx, outcome: outcome, engine: engine,
                                 seconds: Date().timeIntervalSince(started))
        streaming = nil
        stage = .done
    }

    nonisolated static func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { g in
            g.addTask { try await op() }
            g.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw AssistantError.timedOut
            }
            defer { g.cancelAll() }
            guard let first = try await g.next() else { throw AssistantError.timedOut }
            return first
        }
    }
}

// MARK: - Engine choice

enum AnswerEngines {
    /// Apple's on-device model when this device has it ready; otherwise nil with the reason, and the
    /// pilot gets the passages. (Phase 3 adds a downloadable local model between the two.)
    static func current(index: ReferenceIndex?) -> (AnswerEngine?, String?) {
        let status = AppleModelStatus.current()
        if status.available, let e = makeAppleAnswerEngine() { return (e, nil) }
        return (nil, status.reason)
    }
}
