import XCTest
@testable import ATCTranscribe

/// The FAR/AIM search behind "Ask": chunking with exact citations, query normalization and shorthand
/// expansion, and ranking. A small hand-built corpus here; the real one in `ReferenceRetrievalGoldenTests`.
final class ReferenceIndexTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private let p91 = RegulationPart.catalog.first { $0.part == "91" }!

    private func section(_ n: String, _ title: String, _ paras: [String]) -> CFRSection {
        CFRSection(number: n, title: title, subpart: "B", paragraphs: paras)
    }

    private var corpus: (far: [CFRDocument], aim: AIMTextIndex) {
        let filler = String(repeating: "The pilot shall comply with the applicable requirements of this section. ", count: 12)
        let far = CFRDocument(part: p91, heading: "PART 91", subparts: [], sections: [
            section("91.151", "Fuel requirements for flight in VFR conditions.", [
                "(a) No person may begin a flight in an airplane under VFR conditions unless there is enough fuel to fly to the first point of intended landing and, assuming normal cruising speed—",
                "(1) During the day, to fly after that for at least 30 minutes; or",
                "(2) At night, to fly after that for at least 45 minutes.",
            ]),
            section("91.185", "IFR operations: Two-way radio communications failure.", [
                "(a) General. Unless otherwise authorized by ATC, each pilot who has two-way radio communications failure when operating under IFR shall comply with the rules of this section. " + filler,
                "(b) VFR conditions. If the failure occurs in VFR conditions, each pilot shall continue the flight under VFR and land as soon as practicable. " + filler,
                "(c) IFR conditions. If the failure occurs in IFR conditions, each pilot shall continue the flight according to the following: " + filler,
            ]),
            section("91.1063", "Testing and training: Applicability and terms used.", [
                "Fuel requirements for program flights at night under VFR conditions follow the program manager's rules.",
            ]),
        ], asOf: "2026-11-12", amendedOn: "2026-11-10", downloaded: Date())
        let aim = AIMTextIndex(edition: "Change 3", pages: [
            AIMTextPage(file: "chap6_section_4.html", chapter: "Chapter 6. Emergency Procedures",
                        title: "Section 4. Two-way Radio Communications Failure", paragraphs: [
                AIMParagraph(id: "6-4-1", title: "Two-way Radio Communications Failure",
                             text: "It is virtually impossible to provide regulations and procedures applicable to all possible situations associated with two-way radio communications failure.",
                             file: "chap6_section_4.html"),
                AIMParagraph(id: "6-4-2", title: "Transponder Operation During Two-way Communications Failure",
                             text: "If an aircraft with a coded radar beacon transponder experiences a loss of two-way radio capability, the pilot should adjust the transponder to reply on Mode A/3, Code 7600.",
                             file: "chap6_section_4.html"),
            ]),
            AIMTextPage(file: "chap3_section_2.html", chapter: "Chapter 3. Airspace", title: "Section 2. Controlled Airspace", paragraphs: [
                AIMParagraph(id: "3-2-4", title: "Class C Airspace",
                             text: "Class C airspace is generally airspace from the surface to 4,000 feet above the airport elevation. Two-way radio communication must be established before entering.",
                             file: "chap3_section_2.html"),
            ]),
        ], downloaded: Date(), missingFigures: 0)
        return ([far], aim)
    }

    private func index() throws -> ReferenceIndex {
        let c = corpus
        return try ReferenceIndex.build(ReferenceChunker.chunks(far: c.far, aim: c.aim), stamp: "s1",
                                        at: dir.appendingPathComponent("ref.sqlite"))
    }

    // MARK: Chunking

    func testShortSectionStaysWhole() {
        let c = ReferenceChunker.chunks(section: corpus.far[0].sections[0], part: p91)
        XCTAssertEqual(c.map(\.citation), ["14 CFR 91.151"])
        XCTAssertTrue(c[0].text.contains("45 minutes"))
        XCTAssertEqual(c[0].target, .far(part: "14-91", section: "91.151"))
    }

    func testLongSectionSplitsByTopLevelParagraph() {
        let c = ReferenceChunker.chunks(section: corpus.far[0].sections[1], part: p91)
        XCTAssertEqual(Set(c.map(\.citation)), ["14 CFR 91.185(a)", "14 CFR 91.185(b)", "14 CFR 91.185(c)"])
        XCTAssertTrue(c.allSatisfy { $0.title.hasPrefix("IFR operations") }, "every piece keeps the section title")
    }

    func testVeryLongTextSplitsAtSentencesKeepingCitation() {
        let long = String(repeating: "This is one sentence about wake turbulence. ", count: 120)
        let c = ReferenceChunker.split("AIM 7-4-1", title: "General", text: long, target: .aim(paragraph: "7-4-1"))
        XCTAssertGreaterThan(c.count, 1)
        XCTAssertTrue(c.allSatisfy { $0.citation == "AIM 7-4-1" })
        XCTAssertEqual(Set(c.map(\.id)).count, c.count, "ids stay unique")
        XCTAssertEqual(c.map(\.text).joined(separator: " ").filter { $0 == "." }.count, 120, "no text lost")
    }

    func testTargetEncodingRoundTrips() {
        for t in [ReferenceTarget.far(part: "14-91", section: "91.155"), .aim(paragraph: "6-4-2")] {
            XCTAssertEqual(ReferenceTarget(encoded: t.encoded), t)
        }
        XCTAssertNil(ReferenceTarget(encoded: "bogus"))
    }

    // MARK: Query

    func testQueryExtractsCitationsAndNormalizesDashes() {
        let q = ReferenceQuery("What does AIM 6−4−2 say, and § 91.185?")
        XCTAssertEqual(q.citations, ["6-4-2", "91.185"])
        XCTAssertFalse(q.terms.contains("aim"), "filler words are dropped")
    }

    func testQueryKeepsTheParagraphLetter() {
        XCTAssertEqual(ReferenceQuery("91.155(b)").citations, ["91.155(b)"])
        XCTAssertEqual(ReferenceQuery("What does 61.57 (c)(1) say").citations, ["61.57(c)"])
    }

    func testFrequencyIsSearchedNotTakenForACitation() {
        let q = ReferenceQuery("What is 121.5 used for?")
        XCTAssertEqual(q.citations, [])
        XCTAssertTrue(q.terms.contains("121.5"), q.terms.description)
        XCTAssertFalse(q.terms.contains("121"))
    }

    func testShorthandExpands() {
        XCTAssertTrue(ReferenceQuery("lost comms in IMC").terms.contains("two-way radio communications failure"))
        XCTAssertTrue(ReferenceQuery("Am I current?").terms.contains("recent flight experience"))
        XCTAssertTrue(ReferenceQuery("class c entry").terms.contains("class c airspace"))
    }

    func testMatchExpressionIsAlwaysQuoted() {
        let expr = ReferenceQuery(#"fuel" OR NEAR(x) * AND"#).matchExpression ?? ""
        XCTAssertFalse(expr.contains("\"\""), expr)
        XCTAssertTrue(expr.split(separator: " OR ").allSatisfy { $0.hasPrefix("\"") && $0.hasSuffix("\"") }, expr)
        XCTAssertNil(ReferenceQuery("what is the").matchExpression)
    }

    // MARK: Search

    func testDirectCitationComesFirst() throws {
        let hits = try index().search("tell me about 91.151")
        XCTAssertEqual(hits.first?.chunk.citation, "14 CFR 91.151")
    }

    func testParagraphAskedForComesFirst() throws {
        for l in ["a", "b", "c"] {
            XCTAssertEqual(try index().search("91.185(\(l))").first?.chunk.citation, "14 CFR 91.185(\(l))")
        }
        XCTAssertEqual(try index().search("91.151(a)").first?.chunk.citation, "14 CFR 91.151", "stored whole")
    }

    func testShorthandFindsTheRule() throws {
        let hits = try index().search("what do I squawk with lost comms", limit: 3)
        XCTAssertTrue(hits.contains { $0.chunk.citation == "AIM 6-4-2" }, hits.map(\.chunk.citation).description)
    }

    func testOnePassagePerCitation() throws {
        let hits = try index().search("two-way radio communications failure IFR", limit: 6)
        let cites = hits.map(\.chunk.citation)
        XCTAssertEqual(cites.count, Set(cites).count, cites.description)
    }

    func testFractionalOwnershipRanksBelowTheGeneralRule() throws {
        let cites = try index().search("VFR night fuel", limit: 3).map(\.chunk.citation)
        let general = try XCTUnwrap(cites.firstIndex(of: "14 CFR 91.151"), cites.description)
        if let k = cites.firstIndex(of: "14 CFR 91.1063") { XCTAssertLessThan(general, k) }
    }

    func testHostileQueryDoesNotThrowOrMatchEverything() throws {
        let idx = try index()
        XCTAssertNoThrow(idx.search(#"") OR 1=1; DROP TABLE chunks; --"#))
        XCTAssertTrue(idx.search("zzzz qqqq").isEmpty)
        XCTAssertTrue(idx.search("").isEmpty)
    }

    func testReopensWithStamp() throws {
        _ = try index()
        let reopened = try XCTUnwrap(ReferenceIndex.open(dir.appendingPathComponent("ref.sqlite")))
        XCTAssertEqual(reopened.stamp, "s1")
        XCTAssertGreaterThan(reopened.count, 4)
        XCTAssertNotNil(reopened.chunk(id: "AIM 6-4-2"))
    }
}

/// Retrieval quality on the real FAR/AIM: does the right citation come back in the top five?
///
/// Needs the corpus, which is derived from FAA/eCFR downloads and not checked in:
///     bash ios/Tools/assistant_eval/pull_corpus.sh      # after downloading FAR/AIM in the simulator app
/// Skipped (not failed) without it.
///
/// TUNED AND UNSEEN SETS, AND WHY. `golden`, `holdout` and `fresh` were all used to tune the pilot
/// shorthand table (the last two on 2026-12-29), so their scores flatter the index. `unseen_questions.json`
/// was written after that and must NOT be tuned against — it is the honest measure. Once you do tune
/// on it, write a new one.
final class ReferenceRetrievalGoldenTests: XCTestCase {
    private struct Q: Decodable { let q: String; let expect: [String] }

    private static let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    private static let corpusDir = testsDir.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Tools/assistant_eval/corpus")

    private func loadIndex() throws -> ReferenceIndex {
        let dir = Self.corpusDir
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("aim_html/index.json").path) else {
            throw XCTSkip("No FAR/AIM corpus at \(dir.path) — run ios/Tools/assistant_eval/pull_corpus.sh")
        }
        let dec = JSONDecoder()
        let far = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("cfr-") }
            .map { try dec.decode(CFRDocument.self, from: Data(contentsOf: dir.appendingPathComponent($0))) }
        let aim = try dec.decode(AIMTextIndex.self, from: Data(contentsOf: dir.appendingPathComponent("aim_html/index.json")))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("golden-\(UUID().uuidString).sqlite")
        return try ReferenceIndex.build(ReferenceChunker.chunks(far: far, aim: aim), stamp: "golden", at: out)
    }

    /// "91.185" matches "14 CFR 91.185(c)" but not "14 CFR 91.1853"; "AIM 7-4-" matches any 7-4-x.
    static func matches(_ citation: String, _ expected: String) -> Bool {
        let key = expected.hasPrefix("AIM ") ? expected : "CFR " + expected
        guard let r = citation.range(of: key) else { return false }
        if key.hasSuffix("-") || key.hasSuffix(".") { return true }
        return citation[r.upperBound...].first.map { !$0.isNumber } ?? true
    }

    private func recall(_ file: String, _ idx: ReferenceIndex) throws -> (Double, [String]) {
        let qs = try JSONDecoder().decode([Q].self, from: Data(contentsOf: Self.testsDir.appendingPathComponent(file)))
        var misses: [String] = []
        for q in qs {
            let cites = idx.search(q.q, limit: 5).map(\.chunk.citation)
            if !cites.contains(where: { c in q.expect.contains { Self.matches(c, $0) } }) {
                misses.append("\(q.q) → \(cites)")
            }
        }
        return (Double(qs.count - misses.count) / Double(qs.count), misses)
    }

    func testTunedSetRecallAt5() throws {
        let (r, misses) = try recall("golden_questions.json", loadIndex())
        XCTAssertGreaterThanOrEqual(r, 0.95, misses.joined(separator: "\n"))
    }

    func testPilotWordedRecallAt5() throws {
        for f in ["holdout_questions.json", "fresh_questions.json"] {
            let (r, misses) = try recall(f, loadIndex())
            XCTAssertGreaterThanOrEqual(r, 0.95, "\(f)\n" + misses.joined(separator: "\n"))
        }
    }

    /// A floor, not a target: 80% when written (2026-12-29).
    func testUnseenRecallAt5() throws {
        let (r, misses) = try recall("unseen_questions.json", loadIndex())
        XCTAssertGreaterThanOrEqual(r, 0.75, misses.joined(separator: "\n"))
    }

    func testCitationMatching() {
        XCTAssertTrue(Self.matches("14 CFR 91.185(c)", "91.185"))
        XCTAssertFalse(Self.matches("14 CFR 91.1853", "91.185"))
        XCTAssertTrue(Self.matches("AIM 7-4-6", "AIM 7-4-"))
        XCTAssertFalse(Self.matches("AIM 6-4-12", "AIM 6-4-1"))
        XCTAssertTrue(Self.matches("49 CFR 830.5(a)", "830.5"))
    }
}
