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
}
