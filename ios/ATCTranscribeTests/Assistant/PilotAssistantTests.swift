import XCTest
@testable import ATCTranscribe

/// The assistant's safety contract, tested without any model: an answer is shown only when it cites a
/// passage it was given; anything else it cites is flagged; cockpit facts carry their age; the prompt
/// fits the on-device model.
final class PilotAssistantTests: XCTestCase {

    private func chunk(_ cite: String, _ title: String = "T", _ text: String = "Body.") -> ReferenceChunk {
        let target: ReferenceTarget = cite.hasPrefix("AIM ") ? .aim(paragraph: String(cite.dropFirst(4)))
                                                              : .far(part: "14-91", section: CitationVerifier.key(cite) ?? "")
        return ReferenceChunk(id: cite, citation: cite, title: title, text: text, target: target)
    }


    // MARK: Citation keys

    func testCitationKeys() {
        XCTAssertEqual(CitationVerifier.key("14 CFR 91.185(c)"), "91.185")
        XCTAssertEqual(CitationVerifier.key("§ 61.57"), "61.57")
        XCTAssertEqual(CitationVerifier.key("AIM 6−4−2"), "6-4-2")
        XCTAssertEqual(CitationVerifier.key("AIM para 5-3-8."), "5-3-8")
        XCTAssertNil(CitationVerifier.key("the regulations"))
    }

    // MARK: Sentence picks

    private let rule185c = "(c) IFR conditions. If the failure occurs in IFR conditions, each pilot shall continue the flight according to the following. By the route assigned in the last ATC clearance received."
    private let rule642 = "If an aircraft with a coded radar beacon transponder experiences a loss of two-way radio capability, the pilot should adjust the transponder to reply on Mode A/3, Code 7600."

    private var pickRequest: AnswerRequest {
        AnswerRequest(question: "lost comms?", passages: [
            chunk("14 CFR 91.185(c)", "IFR operations: Two-way radio communications failure.", rule185c),
            chunk("AIM 6-4-2", "Transponder Operation", rule642),
        ], context: CockpitContext(facts: [CockpitFact(label: "Position", value: "4,500 ft MSL")], takenAt: Date()))
    }

    func testSentencesAreNumberedAcrossPassages() {
        let s = pickRequest.sentences
        XCTAssertEqual(s.map(\.number), [1, 2, 3])
        XCTAssertEqual(s.map(\.source.citation), ["14 CFR 91.185(c)", "14 CFR 91.185(c)", "AIM 6-4-2"])
        XCTAssertEqual(s[1].text, "By the route assigned in the last ATC clearance received.")
        let p = AssistantPrompt.prompt(pickRequest)
        XCTAssertTrue(p.contains("[AIM 6-4-2] Transponder Operation\n3. If an aircraft"), p)
    }

    func testPickedSentencesAreShownExactly() {
        let raw = EngineAnswer(answerable: true, summary: "Fly the route in your last clearance and squawk 7600.", sentences: [2, 3, 2])
        guard case .answered(let summary, let quotes, let flags) = PilotAssistant.judge(raw, request: pickRequest) else {
            return XCTFail("expected an answer")
        }
        XCTAssertEqual(quotes.map(\.text), ["By the route assigned in the last ATC clearance received.", rule642], "dedupes repeated picks")
        XCTAssertEqual(quotes.map(\.source.citation), ["14 CFR 91.185(c)", "AIM 6-4-2"])
        XCTAssertEqual(summary, "Fly the route in your last clearance and squawk 7600.")
        XCTAssertTrue(flags.isEmpty)
    }

    func testStreamingAnswerNeverShowsTheSummary() {
        let raw = EngineAnswer(answerable: true, summary: "Squawk 7600.", sentences: [3])
        guard case .answered(let summary, let quotes, _) = PilotAssistant.judge(raw, request: pickRequest, final: false) else { return XCTFail() }
        XCTAssertNil(summary, "an unfinished summary hasn't been checked")
        XCTAssertEqual(quotes.count, 1)
    }

    func testNonexistentPicksAreIgnoredAndFlagged() {
        let raw = EngineAnswer(answerable: true, summary: "", sentences: [3, 9, 0])
        guard case .answered(let summary, let quotes, let flags) = PilotAssistant.judge(raw, request: pickRequest) else { return XCTFail() }
        XCTAssertNil(summary)
        XCTAssertEqual(quotes.count, 1)
        XCTAssertEqual(flags, ["The model pointed to 2 sentences that don't exist; they were ignored."])
    }

    func testNoRealPickShowsNothing() {
        let raw = EngineAnswer(answerable: true, summary: "Request a contact approach.", sentences: [42])
        guard case .passagesOnly(let why) = PilotAssistant.judge(raw, request: pickRequest) else {
            return XCTFail("nothing the model wrote may be shown without a real sentence")
        }
        XCTAssertTrue(why.contains("didn't point"), why)
    }

    func testSummaryWithAnInventedFigureIsDropped() {
        let raw = EngineAnswer(answerable: true, summary: "Squawk 7600 and climb to 6,000 feet.", sentences: [3])
        guard case .answered(let summary, let quotes, let flags) = PilotAssistant.judge(raw, request: pickRequest) else { return XCTFail() }
        XCTAssertNil(summary)
        XCTAssertEqual(quotes.count, 1, "the sentence is still shown")
        XCTAssertTrue(flags.contains { $0.contains("6000") }, flags.description)
    }

    func testSummaryFiguresFromCockpitFactsAndCitationsAreFine() {
        let raw = EngineAnswer(answerable: true, summary: "At 4,500 ft, AIM 6-4-2 and 91.185 say squawk 7600.", sentences: [3])
        guard case .answered(let summary, _, let flags) = PilotAssistant.judge(raw, request: pickRequest) else { return XCTFail() }
        XCTAssertNotNil(summary, flags.description)
    }

    func testHighlightPicksTheSentenceThatAnswers() {
        let c = chunk("14 CFR 91.151", "Fuel requirements for flight in VFR conditions.",
                      "No person may begin a flight in an airplane under VFR conditions without fuel. During the day, to fly after that for at least 30 minutes. At night, to fly after that for at least 45 minutes.")
        XCTAssertEqual(ReferenceHighlight.best(in: c, for: ReferenceQuery("fuel reserve at night")),
                       "At night, to fly after that for at least 45 minutes.")
        XCTAssertNil(ReferenceHighlight.best(in: c, for: ReferenceQuery("parachute")))
    }

    func testHighlightKeepsASubItemWithItsOwnParagraph() {
        let c = chunk("14 CFR 91.151", "Fuel", """
            (a) No person may begin a flight in an airplane unless there is enough fuel to fly.
            (1) During the day, to fly after that for at least 30 minutes.
            (2) At night, to fly after that for at least 45 minutes.
            (b) No person may begin a flight in a rotorcraft unless there is enough fuel.
            (1) In a rotorcraft hover case, at least 20 minutes more.
            """)
        XCTAssertEqual(ReferenceHighlight.best(in: c, for: ReferenceQuery("night")),
                       "(a) No person may begin a flight in an airplane unless there is enough fuel to fly. … (2) At night, to fly after that for at least 45 minutes.")
        XCTAssertEqual(ReferenceHighlight.best(in: c, for: ReferenceQuery("hover")),
                       "(b) No person may begin a flight in a rotorcraft unless there is enough fuel. (1) In a rotorcraft hover case, at least 20 minutes more.")
    }

    func testPilotWordingReachesTheRulesWording() {
        XCTAssertTrue(ReferenceQuery("my radio died").terms.contains("two-way radio communications failure"))
        XCTAssertFalse(ReferenceQuery("mode s device").terms.contains("icing"), "\"ice\" inside another word")
        XCTAssertTrue(ReferenceQuery("class C entry").terms.contains("operations in class c airspace"))
        XCTAssertFalse(ReferenceQuery("cloud clearance in class D").terms.contains("operations in class d airspace"))
    }

    func testListMarkersAreNotFigures() {
        XCTAssertEqual(CitationVerifier.unsupportedFigures(in: "Per (c)(1) and (2), fly the assigned route.", support: ""), [])
    }

    func testFrequencyIsAFigureNotACitation() {
        XCTAssertEqual(CitationVerifier.unsupportedFigures(in: "Try 121.5 per 91.185.", support: ""), ["121.5"])
        XCTAssertEqual(CitationVerifier.unsupportedFigures(in: "Set 29.92.", support: "altimeter 29.92"), [])
    }

    func testNotAnswerableIsNotCovered() {
        XCTAssertEqual(PilotAssistant.judge(EngineAnswer(answerable: false, summary: "x", sentences: [3]), request: pickRequest), .notCovered)
    }

    func testPromptFitsBudget() {
        let long = String(repeating: "This is a sentence about the rule in question here. ", count: 40)
        let many = (1...10).map { chunk("14 CFR 91.\(100 + $0)", "Section \($0)", long) }
        let ctx = CockpitContext(facts: [CockpitFact(label: "Aircraft", value: "N1 C172")], takenAt: Date())
        let p = AssistantPrompt.prompt(AnswerRequest(question: "q", passages: many, context: ctx))
        XCTAssertLessThanOrEqual(p.count, AssistantPrompt.maxPromptChars + 200)
        XCTAssertTrue(p.contains("[14 CFR 91.101]"))
        XCTAssertTrue(p.contains("- Aircraft: N1 C172"), "cockpit facts always make it in")
    }

    // MARK: Cockpit context

    func testContextStatesMissingThingsAndWeatherAge() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var i = CockpitInputs()
        i.now = now
        i.planAirports = [("departure", "BED"), ("destination", "KACK")]
        i.weather = [.init(station: "KBED", raw: "KBED 151854Z 27010KT 10SM CLR 12/M02 A3012",
                           observed: now.addingTimeInterval(-47 * 60), category: "VFR")]
        let ctx = CockpitContext.build(i)
        let byLabel = Dictionary(uniqueKeysWithValues: ctx.facts.map { ($0.label, $0.value) })
        XCTAssertEqual(byLabel["Aircraft"], "none selected (no performance figures available)")
        XCTAssertEqual(byLabel["Position"], "unavailable (no trusted GPS fix)")
        XCTAssertNotNil(byLabel["METAR KBED (47 min old, VFR)"], ctx.facts.map(\.label).description)
        XCTAssertEqual(byLabel["Weather not stored"], "destination KACK")
    }

    func testContextAircraftAndPositionRelativeToNearest() {
        var i = CockpitInputs()
        var a = CockpitInputs.Aircraft(); a.callsign = "N8925T"; a.type = "Piper Seneca"
        a.glideRatio = 9; a.bestGlideKts = 88; a.turnbackFtAGL = 700
        i.aircraft = a
        let bed = Coord(lat: 42.4699, lon: -71.2890)
        i.position = Coord(lat: 42.6, lon: -71.1)
        i.altitudeFtMSL = 4512; i.groundSpeedKt = 121.4; i.trackDeg = 359.6; i.gpsSource = "device GPS"
        i.nearest = [.init(ident: "KBED", name: "Hanscom Field", distanceNm: 11.6, bearingTrueDeg: 225,
                           glide: "in glide, 1,800 ft to spare above a 1,000 ft arrival", category: "VFR",
                           longestRunwayFt: 7011, coord: bed)]
        i.nearestFromGlideModel = true
        let f = Dictionary(uniqueKeysWithValues: CockpitContext.build(i).facts.map { ($0.label, $0.value) })
        XCTAssertEqual(f["Aircraft"], "N8925T Piper Seneca: best glide 9:1 at 88 kt, pilot's turn-back minimum 700 ft AGL")
        let pos = try! XCTUnwrap(f["Position"])
        XCTAssertTrue(pos.hasPrefix("11.4 NM NE of KBED"), pos)
        XCTAssertTrue(pos.contains("4,512 ft MSL") && pos.contains("track 000° true") && pos.contains("device GPS"), pos)
        let near = try! XCTUnwrap(f["Nearest airports (ranked by the app's glide assessment)"])
        XCTAssertTrue(near.contains("in glide, 1,800 ft to spare") && near.contains("longest runway 7,011 ft"), near)
    }

    func testCompass() {
        XCTAssertEqual(CockpitContext.compass(0), "N")
        XCTAssertEqual(CockpitContext.compass(44), "NE")
        XCTAssertEqual(CockpitContext.compass(350), "N")
        XCTAssertEqual(CockpitContext.compass(200), "SSW")
    }

    // MARK: Last-known weather

    @MainActor
    func testLastKnownWeatherPersistsNewestAndExpires() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func metar(_ epoch: Int, _ raw: String) throws -> Metar {
            try JSONDecoder().decode(Metar.self, from: Data(#"{"icaoId":"KBED","rawOb":"\#(raw)","obsTime":\#(epoch),"fltCat":"VFR"}"#.utf8))
        }
        let w = LastKnownWeather(directory: dir)
        try w.record([metar(Int(now.timeIntervalSince1970) - 3600, "OLD")], now: now)
        try w.record([metar(Int(now.timeIntervalSince1970) - 600, "NEW")], now: now)
        try w.record([metar(Int(now.timeIntervalSince1970) - 7200, "OLDER")], now: now)
        XCTAssertEqual(w.entry("BED", now: now)?.raw, "NEW", "FAA ident finds the K- station; newest wins")
        XCTAssertEqual(LastKnownWeather(directory: dir).entry("KBED", now: now)?.raw, "NEW", "survives relaunch")
        XCTAssertNil(w.entry("KBED", now: now.addingTimeInterval(3 * 86_400)), "too old to be weather")
    }

    // MARK: Pipeline

    private struct StubEngine: AnswerEngine {
        let displayName = "Stub"
        let reply: EngineAnswer?
        func answer(_ r: AnswerRequest, partial: @escaping @Sendable (EngineAnswer) -> Void) async throws -> EngineAnswer {
            guard let a = reply else { throw AssistantError.declined }
            partial(EngineAnswer(answerable: true, summary: "", sentences: a.sentences))
            return a
        }
    }

    @MainActor
    private func run(_ engine: AnswerEngine?, hot: Bool = false, question: String = "lost comms squawk") async throws -> AssistantResult {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let lib = FARAIMLibrary(directory: dir)
        let p91 = RegulationPart.catalog.first { $0.part == "91" }!
        let doc = CFRDocument(part: p91, heading: "PART 91", subparts: [], sections: [
            CFRSection(number: "91.185", title: "IFR operations: Two-way radio communications failure.", subpart: "B",
                       paragraphs: ["(a) General. Each pilot who has two-way radio communications failure shall squawk 7600."]),
        ], asOf: "2026-11-12", amendedOn: "2026-11-10", downloaded: Date())
        try JSONEncoder().encode(doc).write(to: dir.appendingPathComponent("cfr-14-91.json"))
        let reopened = FARAIMLibrary(directory: dir)
        _ = lib
        let store = ReferenceIndexStore(library: reopened)
        let assistant = PilotAssistant()
        assistant.engineOverride = { (engine, engine == nil ? "No model in this test." : nil) }
        assistant.ask(question, context: .empty, hot: hot, store: store)
        for _ in 0..<200 where assistant.result == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        return try XCTUnwrap(assistant.result)
    }

    @MainActor
    func testPipelineAnswersWithVerifiedSource() async throws {
        let stub = StubEngine(reply: EngineAnswer(answerable: true, summary: "Squawk 7600.", sentences: [1]))
        let r = try await run(stub)
        guard case .answered(let summary, let quotes, _) = r.outcome else { return XCTFail("\(r.outcome)") }
        XCTAssertEqual(summary, "Squawk 7600.")
        XCTAssertEqual(quotes.map(\.source.citation), ["14 CFR 91.185"])
        XCTAssertEqual(r.engine, "Stub")
        XCTAssertFalse(r.passages.isEmpty, "passages are always shown with the answer")
    }

    @MainActor
    func testPipelineWithoutModelShowsPassagesAndWhy() async throws {
        let r = try await run(nil)
        XCTAssertEqual(r.outcome, .passagesOnly(why: "No model in this test."))
        XCTAssertFalse(r.passages.isEmpty)
    }

    @MainActor
    func testNoPassagesMeansNoModelRun() async throws {
        let r = try await run(StubEngine(reply: EngineAnswer(answerable: true, summary: "x", sentences: [1])), question: "zzzz qqqq")
        XCTAssertEqual(r.outcome, .notCovered)
        XCTAssertNil(r.engine)
        XCTAssertTrue(r.passages.isEmpty)
    }

    @MainActor
    func testAIMPDFAloneIsNothingToAsk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try Data("pdf".utf8).write(to: dir.appendingPathComponent("aim.pdf"))
        try JSONEncoder().encode(AIMEdition(sourceURL: "u", edition: "AIM", lastModified: nil, bytes: 3, downloaded: Date()))
            .write(to: dir.appendingPathComponent("aim.json"))
        let lib = FARAIMLibrary(directory: dir)
        XCTAssertTrue(lib.hasAnything)
        XCTAssertFalse(lib.hasSearchableText)
    }

    @MainActor
    func testHotDeviceSkipsModel() async throws {
        let r = try await run(StubEngine(reply: EngineAnswer(answerable: true, summary: "x", sentences: [1])), hot: true)
        guard case .passagesOnly(let why) = r.outcome else { return XCTFail() }
        XCTAssertTrue(why.contains("hot"))
    }

    @MainActor
    func testEngineErrorFallsBackToPassages() async throws {
        let r = try await run(StubEngine(reply: nil))
        guard case .passagesOnly(let why) = r.outcome else { return XCTFail() }
        XCTAssertTrue(why.contains("declined"), why)
    }

    func testTimeoutFires() async {
        do {
            _ = try await PilotAssistant.withTimeout(0.05) { try await Task.sleep(nanoseconds: 2_000_000_000); return 1 }
            XCTFail("should time out")
        } catch {
            XCTAssertEqual(error as? AssistantError, .timedOut)
        }
    }
}
