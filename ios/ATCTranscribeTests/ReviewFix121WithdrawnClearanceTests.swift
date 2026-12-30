import XCTest
@testable import ATCTranscribe

/// A clearance ATC takes back is not left on offer, whether it is taken back in the same transmission or the next.
@MainActor
final class WithdrawnClearanceTests: XCTestCase {

    override func setUp() {
        super.setUp()
        UserDefaults.standard.set(false, forKey: "atc.map.tfrs")
        FlightPlan.clear()
    }
    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "atc.map.tfrs")
        FlightPlan.clear()
        super.tearDown()
    }

    private let own = OwnshipIdentity(callsign: "N8925T", aircraftType: "Piper Seneca")

    private func offered(_ said: String) -> String? {
        ATCCommandParser.parse(ATCNormalize.normalize(said), grounding: .init(fixes: ["BOSOX"], approachRunways: ["04"]),
                               addressee: own.addressee(airlineStarts: ["november"]))?.target
    }

    func testCancelledInTheSameTransmission() {
        XCTAssertEqual(offered("November eight niner two five tango cleared direct BOSOX"), "BOSOX")
        XCTAssertEqual(offered("November eight niner two five tango cleared ILS runway four left approach"), "04L")
        for word in ["cancelled", "canceled"] {
            XCTAssertNil(offered("November eight niner two five tango cleared direct BOSOX, clearance \(word)"), word)
            XCTAssertNil(offered("November eight niner two five tango cleared ILS runway four left, approach clearance \(word)"), word)
        }
    }

    /// The correction step may not remove the word either.
    func testTheCorrectionKeepsCancelled() {
        let v = CorrectionValidator(allowed: ["cleared", "direct", "clearance", "cancelled", "canceled"])
        for word in ["cancelled", "canceled"] {
            let edit = CorrectionEdit(from: "clearance \(word)", to: "clearance", reason: "t", backend: "t")
            XCTAssertFalse(v.validate(raw: "cleared direct bosox clearance \(word)", edits: [edit], backend: "t").changed, word)
        }
    }

    // MARK: in the next one

    private func record(_ text: String, _ role: TurnRole, callsign: String? = nil) -> TranscriptRecord {
        var r = TranscriptRecord(text: text, streamStartS: 0, streamEndS: 0, audioDurationMs: 0, captureToTextMs: 0,
                                 transcribeMs: 0, realTimeFactor: 0, prompt: "", corrected: text, corrections: [], timestamp: "")
        r.role = role; r.callsign = callsign
        return r
    }

    /// Is the offer still up after `text`?
    private func stays(after text: String, _ role: TurnRole = .controller, callsign: String? = nil,
                       offer id: String = "earlier") -> Bool {
        let m = AppModel()
        m.diagnosticActive = true                 // no downloads for the plan
        m.efbSuggestionsEnabled = true
        m.flightPlan = FlightPlan(aircraftType: "Piper Seneca", callsign: "N8925T")
        m.efbSuggestion = EFBSuggestion.make(id: id, command: ATCCommand(kind: .clearedApproach, target: "04L", qualifier: "ILS"),
                                             source: "")
        m.interpretForEFB([record(text, role, callsign: callsign)])
        return m.efbSuggestion != nil
    }

    func testCancelledInTheNextTransmission() {
        let words = "November eight niner two five tango cancel approach clearance"
        // It has no controller word in it, so the tagger takes it for a pilot. It still counts.
        XCTAssertEqual(TurnRoleTagger.classify(words, knowledge: nil).role, .pilot)
        XCTAssertFalse(stays(after: words, .pilot, callsign: "N8925T"))
        XCTAssertFalse(stays(after: words))
        XCTAssertFalse(stays(after: "November eight niner two five tango disregard, turn left heading three six zero"))
        XCTAssertFalse(stays(after: "November eight niner two five tango approach clearance cancelled, maintain three thousand"))
        XCTAssertFalse(stays(after: "cancel approach clearance, eight niner two five tango", .pilot, callsign: "N8925T"), "the readback")
    }

    func testDisregardWithNoCallsign() {
        XCTAssertFalse(stays(after: "disregard, continue present heading"))
        XCTAssertFalse(stays(after: "disregard, continue present heading", .unknown))
        XCTAssertTrue(stays(after: "correction, four thousand", .pilot), "some other pilot, about their own words")
        XCTAssertTrue(stays(after: "negative"), "an answer to something else")
    }

    func testOtherTrafficLeavesTheOfferAlone() {
        XCTAssertTrue(stays(after: "Delta 890 cancel approach clearance", callsign: "Delta 890"))
        XCTAssertTrue(stays(after: "November eight niner two five tango altimeter two niner niner two"))
        XCTAssertTrue(stays(after: "Delta 890 contact tower", callsign: "Delta 890"))
    }

    /// The pilot asked for this one. A cancelled approach is a reason to fly it.
    func testTheMissedApproachQuestionIsNotATCsToWithdraw() {
        XCTAssertTrue(stays(after: "November eight niner two five tango cancel approach clearance", offer: "missed-KBOS-I04L"))
    }
}
