import XCTest
@testable import ATCTranscribe

/// What the app SAYS when a recording stops — the half of the logbook fix that is not about data.
///
/// ⚠️ EVERY TEST HERE PINS A SENTENCE THAT USED TO BE SILENCE. The crash-recovery work fixed the
/// data and left the pilot no way to read the outcome: stopping a recording that caught no fix set
/// `pendingLoggedFlight = nil` and returned, and pressing REC over a recovered recording hit a guard
/// that returned. Both are correct behaviour and both looked, from the cockpit, like a broken
/// button — which is how "flights are not saving to the logbook" was reported.
///
/// Each recorder gets its own temp directory. A default `FlightRecorder` reads the app's real
/// Application Support folder, so a test sharing it could read and overwrite a pilot's live flight.
@MainActor
final class LogbookSaveFeedbackTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("feedback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Past the few seconds in which a second tap on REC counts as a bounce.
    private var later: Date { Date().addingTimeInterval(FlightRecorder.bounceGuardSec + 1) }

    private func recorder() -> FlightRecorder { FlightRecorder(directory: dir) }

    private func crashedRecorder(points: Int = 12) -> FlightRecorder {
        let r = FlightRecorder(directory: dir)
        var i = 0
        r.fixProvider = {
            i += 1
            return BreadcrumbFix(coord: Coord(lat: 33.0 + Double(i) * 0.0017, lon: -97.0),
                                 altFt: 3_500, speedKt: 110, track: 0, source: .device)
        }
        r.startRecording(aircraftCallsign: "N123AB")
        for _ in 0..<points { r.forceSampleForTests() }
        return FlightRecorder(directory: dir)        // the relaunch — comes back `.recovered`
    }

    // MARK: - the two silences

    /// THE REPORTED DOUBT. A recording that caught no fix produces no flight and no save sheet, and
    /// without a word about it the pilot cannot tell that from a flight that saved.
    func testStoppingARecordingThatCaughtNothingSaysSo() {
        let r = recorder()
        let model = AppModel(flightRecorder: r)
        r.fixProvider = { nil }                      // no GPS for the whole recording
        r.startRecording(aircraftCallsign: "N123AB")
        r.forceSampleForTests()
        XCTAssertTrue(r.trail.isEmpty, "setup: nothing was recorded")

        model.toggleFlightRecording(now: later)

        XCTAssertNil(model.pendingLoggedFlight, "there is genuinely no flight to save")
        let said = model.transientMessage
        XCTAssertNotNil(said, "and the app has to say that out loud")
        XCTAssertTrue(said?.text.contains("Nothing to save") == true)
        XCTAssertEqual(said?.tone, .warn, "it explains a non-event, which needs the longer read")
    }

    /// ⚠️ THE SILENCE THE CRASH FIX ITSELF CREATED. `startRecording` refuses over `.recovered` — that
    /// guard is what stops the first REC tap after a crash destroying the trail — but the refusal
    /// was mute, so the button simply did nothing while an unsaved flight sat on screen.
    func testPressingRecordOverARecoveredFlightExplainsItself() {
        let r = crashedRecorder()
        XCTAssertEqual(r.state, .recovered, "setup: there is a flight waiting")
        let model = AppModel(flightRecorder: r)
        let trailBefore = r.trail.count

        model.toggleFlightRecording(now: later)

        XCTAssertEqual(r.state, .recovered, "the recovered flight is still untouched")
        XCTAssertEqual(r.trail.count, trailBefore, "and still whole")
        XCTAssertFalse(r.isRecording, "no new recording quietly started on top of it")
        let said = model.transientMessage
        XCTAssertNotNil(said, "the dead button has to account for itself")
        XCTAssertTrue(said?.text.contains("recovered") == true)
        XCTAssertEqual(said?.tone, .warn)
    }

    /// Saving a recovered flight goes through the same funnel and, because it DOES produce a flight,
    /// says nothing — the save sheet is the answer.
    func testSavingARecoveredFlightOpensTheSheetAndStaysQuiet() {
        let r = crashedRecorder()
        let model = AppModel(flightRecorder: r)
        model.dismissTransientMessage()              // ignore anything from init

        model.saveRecoveredRecording()

        XCTAssertNotNil(model.pendingLoggedFlight, "the flight reaches the save prompt")
        XCTAssertNil(model.transientMessage, "a visible sheet needs no toast beside it")
    }

    // MARK: - a mistaken tap on REC can be backed out of

    private func liveRecorder(points: Int = 6) -> FlightRecorder {
        let r = recorder()
        var i = 0
        r.fixProvider = {
            i += 1
            return BreadcrumbFix(coord: Coord(lat: 33.0 + Double(i) * 0.0017, lon: -97.0),
                                 altFt: 3_500, speedKt: 110, track: 0, source: .device)
        }
        r.startRecording(aircraftCallsign: "N123AB")
        for _ in 0..<points { r.forceSampleForTests() }
        return r
    }

    /// REC on a running recording opens the save sheet WITHOUT stopping it — the sheet's X depends
    /// on there still being a recording to go back to.
    func testTappingRecordOpensTheSheetAndKeepsRecording() {
        let r = liveRecorder()
        let model = AppModel(flightRecorder: r)
        let points = r.trail.count

        model.toggleFlightRecording(now: later)

        XCTAssertNotNil(model.pendingLoggedFlight, "the save sheet opens")
        XCTAssertTrue(r.isRecording, "but the recording is still running underneath it")
        XCTAssertEqual(r.trail.count, points, "and nothing was cut from the trail")
    }

    /// The X: back to the map, still recording, the trail still growing, nothing pending on disk.
    func testClosingTheSheetCarriesOnRecording() {
        let r = liveRecorder()
        let model = AppModel(flightRecorder: r)
        model.toggleFlightRecording(now: later)

        model.keepRecording()

        XCTAssertNil(model.pendingLoggedFlight, "the sheet is gone")
        XCTAssertTrue(r.isRecording, "the flight carries on")
        // AppModel wired the recorder to its own GPS merge, which has no fix in a test; feed one.
        r.fixProvider = { BreadcrumbFix(coord: Coord(lat: 33.5, lon: -97.0), altFt: 3_500,
                                        speedKt: 110, track: 0, source: .device) }
        let before = r.trail.count
        r.forceSampleForTests()
        XCTAssertEqual(r.trail.count, before + 1, "and keeps laying down breadcrumbs")
        XCTAssertNil(FlightRecorder(directory: dir).recoveredPendingSave,
                     "no half-saved flight is left to resurface at the next launch")
    }

    /// A finger bouncing on REC lands before the first sample. It must neither end the flight nor blame GPS.
    func testASecondTapRightAfterStartingDoesNotEndTheRecording() {
        let r = recorder()
        let model = AppModel(flightRecorder: r)
        r.fixProvider = { nil }                      // the first fix has not arrived
        r.startRecording(aircraftCallsign: "N123AB")

        model.toggleFlightRecording()

        XCTAssertTrue(r.isRecording, "the flight is still being recorded")
        XCTAssertNil(model.pendingLoggedFlight)
        XCTAssertTrue(model.transientMessage?.text.contains("Recording started") == true)
    }

    /// The sheet left open after landing: what the recorder adds behind it stays out of the logbook.
    func testSavingLogsTheFlightTheSheetShowed() throws {
        let r = liveRecorder()
        let model = AppModel(flightRecorder: r)
        model.toggleFlightRecording(now: later)
        let reviewed = try XCTUnwrap(model.pendingLoggedFlight)
        r.fixProvider = { BreadcrumbFix(coord: Coord(lat: 34.5, lon: -97.0), altFt: 600,
                                        speedKt: 60, track: 0, source: .device) }   // the drive home
        r.forceSampleForTests()
        XCTAssertGreaterThan(r.distanceNM, reviewed.distanceNM + 50, "setup: the recorder moved on")

        model.saveFlight(reviewed, callsign: "N123AB", type: "", notes: "")
        defer { model.logbook.delete(reviewed.id) }

        let logged = try XCTUnwrap(model.logbook.flights.first { $0.id == reviewed.id })
        XCTAssertEqual(logged.durationSec, reviewed.durationSec, accuracy: 0.001)
        XCTAssertEqual(logged.distanceNM, reviewed.distanceNM, accuracy: 0.001)
        XCTAssertEqual(logged.breadcrumb.count, reviewed.breadcrumb.count)
        XCTAssertFalse(r.isRecording, "and the recorder stopped")
        XCTAssertNil(FlightRecorder(directory: dir).recoveredPendingSave, "nothing left to resurface")
    }

    /// Discard from the sheet stops the live recorder too — a discarded flight must not keep recording.
    func testDiscardingFromTheSheetStopsTheRecording() {
        let r = liveRecorder()
        let model = AppModel(flightRecorder: r)
        model.toggleFlightRecording(now: later)

        model.discardFlight()

        XCTAssertFalse(r.isRecording, "the recorder stopped")
        XCTAssertNil(model.pendingLoggedFlight)
        XCTAssertTrue(model.transientMessage?.text.contains("discarded") == true)
    }

    // MARK: - the message slot itself

    /// ⚠️ ONE SLOT AND THE NEWEST WINS. A queue would make a pilot wait out stale sentences to reach
    /// the current one; in a cockpit the latest fact is the only one worth the screen. It is also
    /// what keeps this bounded however fast something calls it.
    func testTheNewestMessageReplacesTheOneBeforeIt() {
        let model = AppModel(flightRecorder: recorder())
        model.say("first")
        let first = model.transientMessage
        model.say("second")
        XCTAssertEqual(model.transientMessage?.text, "second")
        XCTAssertNotEqual(model.transientMessage?.id, first?.id, "replaced, not amended")
    }

    func testAnEmptyMessageIsNotSaid() {
        let model = AppModel(flightRecorder: recorder())
        model.say("")
        XCTAssertNil(model.transientMessage, "an empty capsule is worse than none")
    }

    func testDismissingClearsIt() {
        let model = AppModel(flightRecorder: recorder())
        model.say("something")
        XCTAssertNotNil(model.transientMessage)
        model.dismissTransientMessage()
        XCTAssertNil(model.transientMessage)
    }

    /// A warning is usually the longer sentence AND the one read while also flying.
    func testAWarningStaysOnScreenLongerThanAStatement() {
        let warn = TransientMessage(text: "x", icon: "i", tone: .warn)
        let good = TransientMessage(text: "x", icon: "i", tone: .good)
        XCTAssertGreaterThan(warn.visibleSec, good.visibleSec)
        XCTAssertGreaterThanOrEqual(good.visibleSec, 4, "still long enough to read twice")
    }
}
