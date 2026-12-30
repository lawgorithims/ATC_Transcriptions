import XCTest
@testable import ATCTranscribe

/// A clearance that was taken back is not offered, the language model cannot change what was said, and
/// the diarizer hands on all the audio it was given.
final class Fix121TranscriptionTests: XCTestCase {

    // MARK: retraction

    private func heard(_ text: String) -> ATCCommand? {
        let normalized = ATCNormalize.normalize("November eight niner two five tango " + text)
        let me = OwnshipIdentity(callsign: "N8925T", aircraftType: "Piper Seneca")
        XCTAssertTrue(me.isAddressed(inNormalized: normalized), normalized)
        return ATCCommandParser.parse(normalized, grounding: .init(fixes: ["BOSOX"], sids: ["BLZZR6", "CAMRN4"]),
                                      addressee: me.addressee(airlineStarts: ["jetblue"]))
    }

    func testARetractionAnywhereAfterTheCallsignCounts() {
        for text in ["cleared direct BOSOX, negative, fly heading two seven zero",
                     "cleared direct BOSOX unable",
                     "cleared direct BOSOX climb and maintain five thousand disregard",
                     "cleared direct BOSOX if unable advise",
                     "cleared direct BOSOX jetblue one two three disregard",
                     "cleared for the ILS runway four left approach disregard",
                     "cleared ILS runway four left negative",
                     "climb via the blazzer six departure maintain five thousand correction"] {
            XCTAssertNil(heard(text), text)
        }
    }

    func testAGoodClearanceIsStillOffered() {
        for text in ["cleared direct BOSOX", "cleared direct BOSOX climb and maintain five thousand",
                     "cleared direct BOSOX not available"] {
            XCTAssertEqual(heard(text)?.target, "BOSOX", text)
        }
        XCTAssertEqual(heard("cleared for the ILS runway four left approach")?.target, "04L")
        XCTAssertEqual(heard("climb via the blazzer six departure the camron four departure is not in use")?.target, "BLZZR6")
    }

    func testARetractionPastTheTokenCapCounts() {
        let long = "cleared direct bosox " + String(repeating: "a ", count: 80) + "disregard"
        XCTAssertNil(ATCCommandParser.parse(long, grounding: .init(fixes: ["BOSOX"])))
    }

    func testANumericInstructionTakenBackIsNotOffered() {
        func parse(_ s: String) -> ATCInstruction? {
            ATCInstructionParser.parse("american 1 2 3 " + s, grounding: .init(), snap: nil, asr: .init(avgLogprob: -0.2, compressionRatio: 1.2),
                                       addressee: .init(ownshipVariants: [["american", "1", "2", "3"]], callsignStarts: []))
        }
        XCTAssertNotNil(parse("turn left heading 2 7 0"))
        XCTAssertNil(parse("turn left heading 2 7 0 negative"))
        XCTAssertNil(parse("turn left heading 2 7 0 maintain 5 thousand disregard"))
    }

    // MARK: the language model's edits

    private var validator: CorrectionValidator {
        var v = CorrectionValidator(allowed: ["cross", "runway", "three", "hundred", "thousand", "delta", "jetblue",
                                              "aircanada", "air", "canada", "skywest", "united", "climb", "four", "one"])
        v.airlines = ["delta", "jetblue", "aircanada", "skywest", "united"]
        return v
    }
    private func changed(_ raw: String, _ from: String, _ to: String) -> Bool {
        validator.validate(raw: raw, edits: [CorrectionEdit(from: from, to: to, reason: "t", backend: "t")], backend: "t").changed
    }

    func testANegationCannotBeRemovedOrAdded() {
        XCTAssertFalse(changed("do not cross runway 4 left", "do not cross", "cross"))
        XCTAssertFalse(changed("don't cross runway 4 left", "don't cross", "cross"))
        XCTAssertFalse(changed("negative cross runway 4", "negative cross runway", "cross runway"))
        XCTAssertFalse(changed("cross runway 4", "cross runway", "not cross runway"))
    }

    func testASizeOrAnOppositeCannotBeChanged() {
        XCTAssertFalse(changed("maintain three thousand", "three thousand", "three hundred"))
        XCTAssertFalse(changed("contact four point one", "four point one", "four one"))
        XCTAssertFalse(changed("contact 128.7", "128.7", "1287"))
        XCTAssertFalse(changed("traffic above you", "above", "below"))
    }

    func testAnAirlineCannotBecomeAnother() {
        XCTAssertFalse(changed("jetblue six heavy", "jetblue", "Delta"))
        XCTAssertFalse(changed("united six heavy", "united", "Air Canada"))
        XCTAssertFalse(changed("air canada six heavy", "air canada", "United"))
        XCTAssertFalse(changed("jetblue six heavy", "jetblue six heavy", "six heavy"))
    }

    func testOrdinaryCorrectionsStillPass() {
        XCTAssertTrue(changed("jet blue six heavy", "jet blue", "JetBlue"))
        XCTAssertTrue(changed("jetblew six heavy", "jetblew", "JetBlue"))
        XCTAssertTrue(changed("sky vest six", "sky vest", "SkyWest"))
        XCTAssertTrue(changed("crass runway 4", "crass", "crass's") || changed("runwey 4", "runwey", "runway"))
        XCTAssertTrue(changed("do not cross runwey 4", "do not cross runwey", "do not cross runway"))
    }

    func testEveryBackendGetsTheAirlineRule() {
        let kb = ATCKnowledgeBase(airlineTelephony: ["DAL": "Delta", "ACA": "Air Canada"], spokenNamesByAirport: [:],
                                  spokenBaseByAirport: [:], phrasesByType: [:], spellingByType: [:],
                                  phonetic: ["A": "alpha"], digits: [:])
        let v = CorrectionValidator.forModel(retrieved: RetrievedContext(block: "", vocab: [], languageSuspect: false),
                                             knowledge: kb, feedKey: nil)
        XCTAssertEqual(v.airlines, ["delta", "aircanada"])
        XCTAssertTrue(v.allowed.contains("delta"))
    }

    // MARK: diarizer

    private func tone(_ n: Int, _ amp: Float, _ freq: Float) -> [Float] {
        (0..<n).map { amp * sin(2 * .pi * freq * Float($0) / 16000) }
    }
    private func quiet(_ n: Int) -> [Float] { [Float](repeating: 0, count: n) }

    /// Every sample comes out once, in order.
    private func assertComplete(_ pieces: [Diarizer.Piece], _ audio: [Float], line: UInt = #line) {
        XCTAssertEqual(pieces.flatMap(\.audio), audio, "all the audio, in order", line: line)
        var at = 0
        for p in pieces { XCTAssertEqual(p.startSample, at, line: line); at += p.audio.count }
    }

    /// 0.017 amplitude is 0.012 RMS: above the squelch, below the diarizer's own silence level.
    func testQuietSpeechBetweenLoudPhrasesIsKept() {
        let audio = tone(8000, 0.5, 500) + tone(4800, 0.017, 900) + tone(8000, 0.1, 1500)
        let pieces = Diarizer().diarize(audio)
        XCTAssertEqual(pieces.count, 2)
        XCTAssertNotEqual(pieces.first?.speaker, pieces.last?.speaker)
        assertComplete(pieces, audio)
    }

    func testOneVoiceWithAQuietMiddleIsOneWholePiece() {
        let audio = tone(4800, 0.04, 500) + tone(9600, 0.02, 500) + tone(4800, 0.04, 500)
        let pieces = Diarizer().diarize(audio)
        XCTAssertEqual(pieces.count, 1)
        assertComplete(pieces, audio)
    }

    func testQuietEndsAndShortPiecesAreKept() {
        let audio = quiet(3200) + tone(8000, 0.5, 500) + quiet(3200) + tone(3200, 0.3, 1500) + quiet(3200)
            + tone(8000, 0.5, 2500) + quiet(3200)
        let pieces = Diarizer().diarize(audio)
        XCTAssertEqual(pieces.count, 2, "the short tone still folds into a neighbour")
        assertComplete(pieces, audio)
    }

    func testABusyFrequencyKeepsItsAudioUnderTheCap() {
        let f: [Float] = [500, 1500, 2500, 3500]
        var audio: [Float] = []
        for k in 0..<12 { audio += tone(4800 + 320 * (k % 3), 0.5, f[k % 4]) + quiet(3200) }
        let pieces = Diarizer().diarize(audio)
        XCTAssertEqual(pieces.count, 8)
        assertComplete(pieces, audio)
    }

    /// The cut goes into the real silence, not into the quiet words beside it.
    func testTheCutIsAtTheQuietestPartOfTheGap() {
        var rms = [Float](repeating: 0.5, count: 60)
        for i in 20..<40 { rms[i] = i < 32 ? 0.012 : 0.001 }
        XCTAssertGreaterThanOrEqual(Diarizer.quietestFrame(rms, 20..<40), 33)
        for i in 20..<40 { rms[i] = 0 }
        XCTAssertEqual(Diarizer.quietestFrame(rms, 20..<40), 30, "all alike: the middle")
    }
}
