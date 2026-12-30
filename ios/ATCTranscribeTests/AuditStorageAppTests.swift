import Combine
import XCTest
@testable import ATCTranscribe

/// The same promises, seen from the save sheet, the notes editor and a shared .fpl.
@MainActor final class AuditStorageAppTests: XCTestCase {

    private var root: URL!
    private var book: URL { root.appendingPathComponent("Logbook", isDirectory: true) }
    private var recorderDir: URL { root.appendingPathComponent("Recorder", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("auditapp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: book, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recorderDir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        lock(false)
        try? FileManager.default.removeItem(at: root)
    }
    private func lock(_ on: Bool) {
        try? FileManager.default.setAttributes([.posixPermissions: on ? 0o555 : 0o755], ofItemAtPath: book.path)
    }

    private func recordingModel() throws -> (AppModel, LoggedFlight) {
        let r = FlightRecorder(directory: recorderDir)
        let model = AppModel(flightRecorder: r, logbook: Logbook(directory: book))
        var i = 0
        r.fixProvider = {
            i += 1
            return BreadcrumbFix(coord: Coord(lat: 33 + Double(i) * 0.0017, lon: -97), altFt: 3_500,
                                 speedKt: 110, track: 0, source: .device)
        }
        r.startRecording(aircraftCallsign: "N123AB")
        for _ in 0..<6 { r.forceSampleForTests() }
        model.toggleFlightRecording(now: Date().addingTimeInterval(FlightRecorder.bounceGuardSec + 1))
        return (model, try XCTUnwrap(model.pendingLoggedFlight))
    }

    /// data-1, state-2, end to end.
    func testAFailedSaveKeepsTheSheetAndTheFlight() throws {
        let (model, reviewed) = try recordingModel()
        lock(true)
        model.dismissTransientMessage()

        let said = model.saveFlight(reviewed, callsign: "N1", type: "", notes: "kept")

        XCTAssertTrue(said?.contains("Not saved") == true)
        XCTAssertNil(model.transientMessage, "nothing claims it was saved")
        XCTAssertEqual(model.pendingLoggedFlight?.id, reviewed.id, "the sheet stays open")
        let relaunched = FlightRecorder(directory: recorderDir)
        XCTAssertEqual(relaunched.recoveredPendingSave?.id, reviewed.id, "the flight the pilot reviewed")
        XCTAssertEqual(relaunched.recoveredPendingSave?.notes, "kept", "with the edits")

        model.keepRecording()
        XCTAssertNotNil(model.pendingLoggedFlight, "there is no recording to go back to")

        lock(false)
        XCTAssertNil(model.saveFlight(reviewed, callsign: "N1", type: "", notes: "kept"), "a second tap saves it")
        XCTAssertNil(model.pendingLoggedFlight)
        XCTAssertEqual(Logbook(directory: book).flights.map(\.id), [reviewed.id])
        XCTAssertNil(FlightRecorder(directory: recorderDir).recoveredPendingSave)
    }

    /// Saved, then closed before the recovery copy went: the flight is offered again and must not be logged twice.
    func testAFlightOfferedAgainAfterItWasSavedIsNotLoggedTwice() throws {
        let (model, reviewed) = try recordingModel()
        model.saveFlight(reviewed, callsign: "", type: "", notes: "")
        model.saveFlight(reviewed, callsign: "", type: "", notes: "again")
        XCTAssertEqual(model.logbook.flights.map(\.notes), ["again"])
    }

    // MARK: a save that cannot work does not hold the map

    /// storage-1: closed for later, the flight is kept with its edits, REC opens it again, and no other
    /// recording takes its place.
    func testAFlightThatWillNotSaveCanBeClosedAndIsStillThere() throws {
        let (model, reviewed) = try recordingModel()
        lock(true)
        XCTAssertNotNil(model.saveFlight(reviewed, callsign: "N1", type: "", notes: "first"))

        model.keepFlightForLater(reviewed, callsign: "N1", type: "", notes: "typed after the failure")

        XCTAssertNil(model.pendingLoggedFlight, "the map is back")
        XCTAssertEqual(model.transientMessage?.tone, .warn)
        XCTAssertTrue(model.transientMessage?.text.contains("not in the logbook") == true)

        model.flightRecorder.startRecording(aircraftCallsign: "N2")
        XCTAssertFalse(model.isRecording, "a second flight would be written over this one")
        model.toggleFlightRecording()
        XCTAssertFalse(model.isRecording)
        XCTAssertEqual(model.pendingLoggedFlight?.id, reviewed.id, "REC opens it again")
        XCTAssertEqual(model.pendingLoggedFlight?.notes, "typed after the failure")
        XCTAssertEqual(FlightRecorder(directory: recorderDir).recoveredPendingSave, model.pendingLoggedFlight)

        lock(false)
        XCTAssertNil(model.saveFlight(reviewed, callsign: "N1", type: "", notes: "done"))
        XCTAssertNil(model.heldFlight)
        XCTAssertEqual(Logbook(directory: book).flights.map(\.notes), ["done"])
        model.flightRecorder.startRecording(aircraftCallsign: "N2")
        XCTAssertTrue(model.isRecording, "and the next flight can be recorded")
        model.discardFlight()
    }

    /// storage-1: the same at the next launch, where the sheet comes up by itself.
    func testAFlightOfferedAtLaunchCanBeClosed() throws {
        let (first, reviewed) = try recordingModel()
        lock(true)
        XCTAssertNotNil(first.saveFlight(reviewed, callsign: "", type: "", notes: "kept"))

        let model = AppModel(flightRecorder: FlightRecorder(directory: recorderDir), logbook: Logbook(directory: book))
        XCTAssertEqual(model.pendingLoggedFlight?.id, reviewed.id)
        model.keepFlightForLater(reviewed, callsign: "", type: "", notes: "kept")
        XCTAssertNil(model.pendingLoggedFlight)
        XCTAssertEqual(model.heldFlight?.id, reviewed.id)
        model.toggleFlightRecording()
        XCTAssertEqual(model.pendingLoggedFlight?.id, reviewed.id)

        model.discardFlight()
        XCTAssertNil(model.heldFlight)
        XCTAssertNil(FlightRecorder(directory: recorderDir).recoveredPendingSave)
    }

    /// storage-1: with no space for the kept copy either, the flight stays in memory and the pilot is told.
    func testAFlightThatCannotBeKeptOnDiskIsHeldInMemoryAndSaysSo() throws {
        let (model, reviewed) = try recordingModel()
        lock(true); lockRecorder(true)
        defer { lockRecorder(false) }
        XCTAssertNotNil(model.saveFlight(reviewed, callsign: "", type: "", notes: ""))
        model.keepFlightForLater(reviewed, callsign: "", type: "", notes: "")
        XCTAssertTrue(model.transientMessage?.text.contains("Keep the app open") == true)
        XCTAssertEqual(model.heldFlight?.id, reviewed.id)
        model.toggleFlightRecording()
        XCTAssertEqual(model.pendingLoggedFlight?.id, reviewed.id)
    }

    /// A flight whose file will not open at launch and will by the first tap on REC. That tap showed nothing at all.
    func testAFlightThatOpensAtTheFirstTapIsOfferedByThatTap() throws {
        let (first, reviewed) = try recordingModel()
        _ = first.flightRecorder.stopRecording()
        let pending = recorderDir.appendingPathComponent("flight_recorder_pending_v1.json")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: pending.path)
        let model = AppModel(flightRecorder: FlightRecorder(directory: recorderDir), logbook: Logbook(directory: book))
        XCTAssertNil(model.heldFlight, "it does not open yet")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: pending.path)

        model.toggleFlightRecording()

        XCTAssertFalse(model.isRecording)
        XCTAssertNotNil(model.pendingLoggedFlight, "the save sheet opens on this tap")
        XCTAssertEqual(model.pendingLoggedFlight?.startedAt, reviewed.startedAt)
        model.discardFlight()
        model.toggleFlightRecording()
        XCTAssertTrue(model.isRecording, "and the next tap records")
        XCTAssertNil(model.pendingLoggedFlight)
        model.discardFlight()
    }

    private func lockRecorder(_ on: Bool) {
        try? FileManager.default.setAttributes([.posixPermissions: on ? 0o555 : 0o755], ofItemAtPath: recorderDir.path)
    }

    /// storage-4: `flights` changes right after the logbook write, so this reads the disk as a kill there would
    /// leave it. The copy must be the same flight as the row, or saving it again logs it twice.
    func testBeingClosedJustAfterTheLogbookWriteLeavesOneFlight() throws {
        let (model, reviewed) = try recordingModel()
        let pending = recorderDir.appendingPathComponent("flight_recorder_pending_v1.json")
        var left: LoggedFlight?
        let watch = model.logbook.$flights.dropFirst().sink { _ in
            left = (try? Data(contentsOf: pending)).flatMap { try? JSONDecoder().decode(LoggedFlight.self, from: $0) }
        }
        defer { watch.cancel() }

        XCTAssertNil(model.saveFlight(reviewed, callsign: "N1", type: "", notes: "icing"))

        XCTAssertEqual(left?.id, reviewed.id)
        XCTAssertEqual(left?.notes, "icing", "with the pilot's edits")
        let again = try XCTUnwrap(left)
        XCTAssertNil(model.saveFlight(again, callsign: "N1", type: "", notes: "icing"))
        XCTAssertEqual(model.logbook.flights.count, 1)
    }

    // MARK: notes editor

    private func note(new: Bool, startedNew: Bool, title: String = "A", unreadable: Bool = false) -> NotesTabView.EditingNote {
        NotesTabView.EditingNote(id: "x", createdAt: Date(), title: title, isNew: new, savedTitle: "A",
                                 startedNew: startedNew, inkUnreadable: unreadable)
    }

    /// 'An open note is only in memory until the pilot taps Done or Library'
    func testAnOpenNoteIsSavedWithoutClosingIt() {
        XCTAssertEqual(note(new: true, startedNew: true).step(dirty: true, hasInk: true, closing: false), .saveInk)
        XCTAssertEqual(note(new: false, startedNew: false).step(dirty: true, hasInk: true, closing: false), .saveInk)
        XCTAssertEqual(note(new: false, startedNew: true).step(dirty: false, hasInk: true, closing: false), .nothing,
                       "already saved and unchanged")
    }

    func testBlankNewNotesAreStillNotKept() {
        XCTAssertEqual(note(new: true, startedNew: true).step(dirty: false, hasInk: false, closing: true), .nothing)
        XCTAssertEqual(note(new: false, startedNew: true).step(dirty: true, hasInk: false, closing: true), .delete,
                       "saved while open, then erased before Done")
    }

    /// Once a note is saved while open, a title typed afterwards must still be kept.
    func testATitleTypedAfterTheInkWasSavedIsKept() {
        XCTAssertEqual(note(new: false, startedNew: true, title: "B").step(dirty: false, hasInk: true, closing: true), .saveTitle)
    }

    func testABlankPageNeverReplacesInkThatWouldNotOpen() {
        let n = note(new: false, startedNew: false, unreadable: true)
        XCTAssertEqual(n.step(dirty: true, hasInk: false, closing: true), .nothing)
        XCTAssertEqual(n.step(dirty: true, hasInk: true, closing: true), .saveInk)
    }

    // MARK: a shared .fpl

    /// state-14
    func testOpeningAPlanSaysSoOnTheMapAndLeavesNothingBehind() throws {
        let model = AppModel(flightRecorder: FlightRecorder(directory: recorderDir), logbook: Logbook(directory: book))
        let url = root.appendingPathComponent("broken.fpl")
        try Data("not a plan".utf8).write(to: url)
        model.selectedTab = .plates
        model.dismissTransientMessage()
        let strip = model.detail

        ATCTranscribeApp.openPlan(url, in: model)

        XCTAssertEqual(model.selectedTab, .map)
        XCTAssertTrue(model.transientMessage?.text.contains("broken.fpl") == true)
        XCTAssertEqual(model.transientMessage?.tone, .warn)
        XCTAssertEqual(model.detail, strip, "the strip is not left describing it")
    }

    /// storage-3: the import's good news must not replace the warning that an approach went.
    func testOpeningAPlanStillSaysWhichApproachItRemoved() throws {
        let model = AppModel(flightRecorder: FlightRecorder(directory: recorderDir), logbook: Logbook(directory: book))
        let (plan, airport) = (model.flightPlan, model.airport)
        defer { model.flightPlan = plan; model.airport = airport }
        model.diagnosticActive = true                        // a plan then starts no chart or plate download
        var p = FlightPlan()
        p.departure = "KBOS"; p.destination = "KPVD"
        p.approachProcedure = LoadedProcedure(airport: "KPVD", kind: "IAP", ident: "I05", name: "ILS RWY 5",
                                              runway: "RW05", transition: "", fixes: [])
        model.flightPlan = p
        let url = root.appendingPathComponent("next.fpl")
        try Data("""
        <flight-plan><route><route-point><waypoint-identifier>KBOS</waypoint-identifier></route-point>
        <route-point><waypoint-identifier>KORD</waypoint-identifier></route-point></route></flight-plan>
        """.utf8).write(to: url)

        ATCTranscribeApp.openPlan(url, in: model)

        XCTAssertNil(model.flightPlan?.approachProcedure, "setup: the approach was removed")
        XCTAssertTrue(model.transientMessage?.text.contains("removed: Approach · ILS RWY 5") == true)
        XCTAssertTrue(model.transientMessage?.text.contains("next.fpl") == true)
        XCTAssertEqual(model.transientMessage?.tone, .warn)

        ATCTranscribeApp.openPlan(url, in: model)            // nothing left to remove
        XCTAssertEqual(model.transientMessage?.tone, .good, "an old warning is not repeated")
    }
}
