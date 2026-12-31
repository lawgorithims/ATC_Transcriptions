import XCTest
import SQLite3
@testable import ATCTranscribe

/// A pilot's logbook and notes are never lost, shortened or reported saved when they are not. A full disk
/// is stood in for by a folder that refuses writes: the code sees the same failed write.
@MainActor final class AuditStorageTests: XCTestCase {

    private var root: URL!
    private let fm = FileManager.default
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        lock(root, false)
        try? fm.removeItem(at: root)
    }

    private func lock(_ url: URL, _ on: Bool = true) {
        try? fm.setAttributes([.posixPermissions: on ? 0o555 : 0o755], ofItemAtPath: url.path)
    }
    private func names() -> [String] { ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }
    private func asides(_ stem: String) -> [String] { names().filter { $0.hasPrefix("\(stem).unreadable-") } }

    private func flight(_ i: Int = 0, crumbs: Int = 3) -> LoggedFlight {
        let start = t0.addingTimeInterval(Double(i) * 86_400)
        let trail = (0..<crumbs).map {
            Breadcrumb(t: start.addingTimeInterval(Double($0)), lat: 42, lon: -71 - Double($0) * 0.001,
                       altFt: 3000, speedKt: 120, track: 90)
        }
        return LoggedFlight(id: UUID(), startedAt: start, endedAt: start.addingTimeInterval(3600),
                            durationSec: 3600, distanceNM: 100, maxSpeedKt: 140, avgSpeedKt: 110,
                            maxAltFtMSL: 8500, stops: [], aircraftCallsign: "N8925T", aircraftType: nil,
                            notes: "flight \(i)", breadcrumb: trail)
    }

    // MARK: logbook

    /// data-1, state-2
    func testAFlightThatDidNotReachTheDiskIsNotReportedSaved() {
        let lb = Logbook(directory: root)
        XCTAssertTrue(lb.add(flight(0)))
        lock(root)
        let second = flight(1)
        XCTAssertFalse(lb.add(second))
        XCTAssertEqual(lb.flights.count, 1, "a flight that is not saved is not listed as if it were")
        lock(root, false)
        XCTAssertTrue(lb.add(second), "and the same flight can be tried again")
        XCTAssertEqual(Logbook(directory: root).flights.count, 2)
    }

    /// data-1: an edit stays in memory, says so, and is written when it can be.
    func testAnEditThatWasNotWrittenIsKeptAndTriedAgain() {
        let lb = Logbook(directory: root)
        var f = flight()
        lb.add(f)
        lock(root)
        f.notes = "icing at 9,000"
        XCTAssertFalse(lb.update(f))
        XCTAssertNotNil(lb.saveProblem)
        XCTAssertEqual(lb.flights.first?.notes, "icing at 9,000")
        lb.dismissProblems()
        XCTAssertNotNil(lb.saveProblem, "still not saved, so still said")
        lock(root, false)
        lb.retry()
        XCTAssertNil(lb.saveProblem)
        XCTAssertEqual(Logbook(directory: root).flights.first?.notes, "icing at 9,000")
    }

    func testADeleteThatWasNotWrittenKeepsTheFlight() {
        let lb = Logbook(directory: root)
        let f = flight()
        lb.add(f)
        lock(root)
        XCTAssertFalse(lb.delete(f.id))
        XCTAssertEqual(lb.flights.count, 1)
        XCTAssertNotNil(lb.saveProblem)
    }

    /// data-2: one bad row costs one flight, and the original file survives the next save.
    func testOneUnreadableRowCostsOneFlight() throws {
        let file = root.appendingPathComponent("flights.json")
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode((0..<20).map { flight($0) })) as? [[String: Any]])
        rows[7]["maxSpeedKt"] = nil
        let original = try JSONSerialization.data(withJSONObject: rows)
        try original.write(to: file)

        let lb = Logbook(directory: root)
        XCTAssertEqual(lb.flights.count, 19)
        XCTAssertTrue(lb.loadProblem?.contains("1 flight could not be read") == true)
        XCTAssertTrue(lb.add(flight(30)))

        let kept = asides("flights")
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(try XCTUnwrap(kept.first))), original)
        let next = Logbook(directory: root)
        XCTAssertEqual(next.flights.count, 20)
        XCTAssertNotNil(next.loadProblem, "a missing flight is still told at the next launch")
        next.dismissProblems()
        XCTAssertNil(Logbook(directory: root).loadProblem, "until the pilot has read it")
    }

    /// state-3: a file that is not a list at all.
    func testADamagedLogbookIsSetAsideBeforeAnythingIsWritten() throws {
        let file = root.appendingPathComponent("flights.json")
        let damaged = try Data(JSONEncoder().encode((0..<5).map { flight($0) }).dropLast(3))
        try damaged.write(to: file)

        XCTAssertNotNil(Logbook(directory: root).loadProblem)
        let lb = Logbook(directory: root)                 // a second launch makes no second copy
        XCTAssertTrue(lb.flights.isEmpty)
        XCTAssertTrue(lb.add(flight(9)))

        let kept = asides("flights")
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(try XCTUnwrap(kept.first))), damaged)
    }

    /// data-2, state-3: a file that will not open may be fine later. It is neither moved nor written over.
    func testALogbookThatWillNotOpenIsNotWrittenOver() throws {
        let file = root.appendingPathComponent("flights.json")
        Logbook(directory: root).add(flight(0))
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)

        let lb = Logbook(directory: root)
        XCTAssertTrue(lb.blocked)
        XCTAssertNotNil(lb.loadProblem)
        XCTAssertFalse(lb.add(flight(1)))

        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertTrue(lb.add(flight(1)), "it is opened again before the next save")
        XCTAssertNil(lb.loadProblem)
        XCTAssertEqual(Logbook(directory: root).flights.count, 2)
    }

    /// data-5
    func testTheOldestFlightIsNeverDropped() throws {
        let old = (0..<500).map { flight($0, crumbs: $0 == 0 ? 1000 : 2) }
        try JSONEncoder().encode(old).write(to: root.appendingPathComponent("flights.json"))
        let lb = Logbook(directory: root)
        lb.add(flight(600))
        lb.add(flight(601))

        let back = Logbook(directory: root)
        XCTAssertEqual(back.flights.count, 502)
        let oldest = try XCTUnwrap(back.flights.last)
        XCTAssertEqual(oldest.id, old[0].id)
        XCTAssertEqual(oldest.notes, "flight 0")
        XCTAssertEqual(oldest.breadcrumb.first, old[0].breadcrumb.first)
        XCTAssertEqual(oldest.breadcrumb.last, old[0].breadcrumb.last)
        XCTAssertGreaterThan(oldest.breadcrumb.count, 150, "thinned once, not again at every save")
        XCTAssertLessThanOrEqual(oldest.breadcrumb.count, Logbook.thinnedTrail + 1)
    }

    /// storage-5: one good row beside a bad one, in a folder that refuses the copy. The good row is listed.
    func testAnEditToABlockedLogbookIsNotDroppedInSilence() throws {
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode([flight(0), flight(1)])) as? [[String: Any]])
        rows[0]["maxSpeedKt"] = nil
        try JSONSerialization.data(withJSONObject: rows).write(to: root.appendingPathComponent("flights.json"))
        lock(root)
        let lb = Logbook(directory: root)
        XCTAssertTrue(lb.blocked)
        var f = try XCTUnwrap(lb.flights.first)
        f.notes = "icing at 9,000"

        XCTAssertFalse(lb.update(f))
        XCTAssertTrue(lb.saveProblem?.contains("Not saved") == true)
        XCTAssertFalse(lb.delete(f.id))
        XCTAssertTrue(lb.saveProblem?.contains("Not deleted") == true)
        XCTAssertEqual(lb.flights.count, 1)

        lock(root, false)
        XCTAssertTrue(lb.update(f), "the same edit can be offered again")
        XCTAssertNil(lb.saveProblem)
        XCTAssertEqual(Logbook(directory: root).flights.first?.notes, "icing at 9,000")
    }

    /// The shape build 120 reads: a plain array of flights.
    func testTheFileIsStillAPlainListOfFlights() throws {
        let lb = Logbook(directory: root)
        let f = flight()
        lb.add(f)
        let d = try Data(contentsOf: root.appendingPathComponent("flights.json"))
        XCTAssertEqual(try JSONDecoder().decode([LoggedFlight].self, from: d), [f])
    }

    // MARK: recorder

    private var active: URL { root.appendingPathComponent("flight_recorder_active_v1.json") }
    private var pending: URL { root.appendingPathComponent("flight_recorder_pending_v1.json") }

    private func recording(points: Int = 12) -> FlightRecorder {
        let r = FlightRecorder(directory: root)
        var i = 0
        r.fixProvider = {
            i += 1
            return BreadcrumbFix(coord: Coord(lat: 33 + Double(i) * 0.0017, lon: -97), altFt: 3_500,
                                 speedKt: 110, track: 0, source: .device)
        }
        r.startRecording(aircraftCallsign: "N123AB")
        for _ in 0..<points { r.forceSampleForTests() }
        return r
    }

    /// data-4: when only the finished flight's write fails, the mirror is the last copy.
    func testTheMirrorIsKeptWhenTheFinishedFlightCouldNotBeWritten() throws {
        _ = recording()
        let r = FlightRecorder(directory: root)
        try fm.createDirectory(at: pending, withIntermediateDirectories: true)     // refuses the write
        XCTAssertNotNil(r.stopRecording())
        try fm.removeItem(at: pending)

        let next = FlightRecorder(directory: root)
        XCTAssertEqual(next.state, .recovered, "the flight is still offered back")

        r.clearPendingSave()                                                        // discarded, or logged
        XCTAssertEqual(FlightRecorder(directory: root).state, .idle, "and does not come back once answered")
    }

    /// data-4
    func testARecordingThatIsNotReachingTheDiskSaysSo() {
        let r = recording(points: 1)
        XCTAssertFalse(r.persistFailed)
        lock(root)
        for _ in 0..<12 { r.forceSampleForTests() }
        XCTAssertTrue(r.persistFailed)
        lock(root, false)
        for _ in 0..<12 { r.forceSampleForTests() }
        XCTAssertFalse(r.persistFailed)
    }

    func testARecorderCopyThatWillNotDecodeIsMovedAsideNotOverwritten() throws {
        try Data("{\"half\":".utf8).write(to: active)
        let r = recording()
        XCTAssertNotNil(r.recoveryProblem)
        XCTAssertEqual(asides("flight_recorder_active_v1").count, 1)
    }

    private func hide(_ url: URL, _ on: Bool) throws {
        try fm.setAttributes([.posixPermissions: on ? 0o000 : 0o644], ofItemAtPath: url.path)
    }

    /// The first leg is finished and waiting, but its file will not open. The next leg is cut short.
    func testALegRecordedWhileAWaitingFlightWouldNotOpenSurvivesAKill() throws {
        XCTAssertNotNil(recording().stopRecording())
        try hide(pending, true)
        let r = recording(points: 40)
        XCTAssertTrue(r.isRecording)
        r.setForegrounded(false)
        for name in asides("flight_recorder_pending_v1") { try hide(root.appendingPathComponent(name), false) }
        if fm.fileExists(atPath: pending.path) { try hide(pending, false) }

        let next = FlightRecorder(directory: root)
        XCTAssertEqual(next.state, .recovered)
        XCTAssertEqual(next.trail.count, 40, "the second leg is offered back whole")
        XCTAssertEqual(asides("flight_recorder_pending_v1").count, 1, "and the first is still on the device")
    }

    func testResumingALegBesideAWaitingFlightThatWouldNotOpenKeepsIt() throws {
        XCTAssertNotNil(recording().stopRecording())
        let kept = root.appendingPathComponent("kept")
        try fm.moveItem(at: pending, to: kept)
        recording(points: 20).setForegrounded(false)                                // killed here
        try fm.moveItem(at: kept, to: pending)
        try hide(pending, true)
        let r = FlightRecorder(directory: root)
        XCTAssertEqual(r.state, .recovered)
        r.resumeRecovered()
        r.setForegrounded(false)                                                    // and killed again
        for name in asides("flight_recorder_pending_v1") { try hide(root.appendingPathComponent(name), false) }
        if fm.fileExists(atPath: pending.path) { try hide(pending, false) }
        XCTAssertEqual(FlightRecorder(directory: root).trail.count, 20)
    }

    /// It opens a moment later: the flight is offered again, and nothing is recorded over it.
    func testAWaitingFlightThatOpensLaterIsOfferedAgain() throws {
        let leg = try XCTUnwrap(recording().stopRecording())
        for onReturn in [true, false] {
            try hide(pending, true)
            let r = FlightRecorder(directory: root)
            XCTAssertNil(r.recoveredPendingSave)
            r.setForegrounded(true)
            XCTAssertNil(r.recoveredPendingSave, "still will not open")
            try hide(pending, false)
            if onReturn { r.setForegrounded(true) } else { r.startRecording(aircraftCallsign: "N2") }
            XCTAssertEqual(r.recoveredPendingSave?.id, leg.id)
            XCTAssertEqual(r.state, .idle)
            XCTAssertEqual(asides("flight_recorder_pending_v1"), [])
        }
        let r = FlightRecorder(directory: root)
        XCTAssertEqual(r.recoveredPendingSave?.id, leg.id)
        r.clearPendingSave()
        XCTAssertFalse(fm.fileExists(atPath: pending.path), "answered, so it is not offered a third time")
    }

    /// Two different flights left on disk by an earlier version: the one not offered is kept.
    func testADifferentFlightBesideAFinishedOneIsNotDeleted() throws {
        let leg = try XCTUnwrap(recording().stopRecording())
        let kept = root.appendingPathComponent("kept")
        try fm.moveItem(at: pending, to: kept)
        recording(points: 20).setForegrounded(false)
        let mirror = try Data(contentsOf: active)
        try fm.moveItem(at: kept, to: pending)
        let r = FlightRecorder(directory: root)
        XCTAssertEqual(r.recoveredPendingSave?.id, leg.id)
        XCTAssertNotNil(r.recoveryProblem)
        let aside = try XCTUnwrap(asides("flight_recorder_active_v1").first)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(aside)), mirror)
    }

    /// The same flight in both files is still one flight.
    func testTheLeftoverOfAFinishedFlightIsStillCleared() throws {
        let r = recording()
        r.setForegrounded(false)
        let mirror = try Data(contentsOf: active)
        XCTAssertNotNil(r.stopRecording())
        try mirror.write(to: active)
        let next = FlightRecorder(directory: root)
        XCTAssertNotNil(next.recoveredPendingSave)
        XCTAssertNil(next.recoveryProblem)
        XCTAssertFalse(fm.fileExists(atPath: active.path))
        XCTAssertEqual(asides("flight_recorder_active_v1"), [])
    }

    /// data-11: a stop the aircraft had left keeps its own time when the flight is resumed somewhere else.
    func testResumingAwayFromTheLastStopDoesNotReopenIt() throws {
        let left = try stopsAfterResuming(stoppedFor: 125)
        XCTAssertEqual(left.count, 2, "B is a stop of its own")
        XCTAssertEqual(left.first?.durationSec, 300, "and A keeps its five minutes")

        let still = try stopsAfterResuming(stoppedFor: 3_000)
        XCTAssertEqual(still.count, 1, "never left A: the same stop carries on")
        XCTAssertGreaterThan(still.first?.durationSec ?? 0, 2_990)
    }

    /// One stop at A, which began 3,000 s ago, then one parked sample after a resume. The stationary time is
    /// written into the file, because the recorder reads the real clock and a stop takes two minutes.
    private func stopsAfterResuming(stoppedFor seconds: Double) throws -> [FlightStop] {
        _ = recording()
        var a = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: active)) as? [String: Any])
        let now = Date().timeIntervalSinceReferenceDate
        a["stops"] = [["id": UUID().uuidString, "lat": 33.0, "lon": -97.0,
                       "arrivedAt": now - 3_000, "durationSec": 300]]
        a["stoppedSince"] = now - seconds
        try JSONSerialization.data(withJSONObject: a).write(to: active)

        let r = FlightRecorder(directory: root)
        r.fixProvider = { BreadcrumbFix(coord: Coord(lat: 35, lon: -97), altFt: 600, speedKt: 0,
                                        track: 0, source: .device) }
        r.resumeRecovered()
        r.forceSampleForTests()
        let stops = r.stops
        _ = r.stopRecording()
        r.clearPendingSave()
        return stops
    }

    // MARK: notes

    private func save(_ s: NotesStore, _ id: String, _ title: String, ink: String = "ink") -> Bool {
        s.save(id: id, title: title, drawing: Data(ink.utf8), thumbnail: nil, createdAt: t0, now: t0)
    }

    /// data-3
    func testANoteThatWasNotWrittenIsReported() {
        let s = NotesStore(directory: root)
        lock(root)
        XCTAssertFalse(save(s, NotesStore.newID(), "clearance"))
        XCTAssertNotNil(s.saveProblem)
        XCTAssertTrue(s.notes.isEmpty)
    }

    /// data-3: the ink was written and the index was not.
    func testANoteWhoseIndexWasNotWrittenIsReportedAndItsInkIsFoundAgain() throws {
        let s = NotesStore(directory: root)
        let index = root.appendingPathComponent("index.json")
        try fm.createDirectory(at: index, withIntermediateDirectories: true)       // refuses the write
        let id = NotesStore.newID()
        XCTAssertFalse(save(s, id, "clearance"))
        try fm.removeItem(at: index)

        let next = NotesStore(directory: root)
        XCTAssertEqual(next.notes.map(\.id), [id])
        XCTAssertEqual(next.drawingData(id), Data("ink".utf8))

        s.discardUnlisted(id)
        XCTAssertTrue(NotesStore(directory: root).notes.isEmpty, "one the pilot threw away does not come back")
    }

    /// storage-2: the pilot is told to close the app and open it again, so the ink must be on disk by then.
    func testInkWrittenWhileTheIndexWillNotOpenIsFoundAgain() throws {
        XCTAssertTrue(save(NotesStore(directory: root), NotesStore.newID(), "old"))
        let index = root.appendingPathComponent("index.json")
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: index.path)
        let s = NotesStore(directory: root)
        let id = NotesStore.newID()
        XCTAssertFalse(save(s, id, "clearance"), "still not reported saved")
        XCTAssertEqual(s.drawingData(id), Data("ink".utf8))
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: index.path)

        let next = NotesStore(directory: root)
        XCTAssertEqual(next.notes.count, 2)
        XCTAssertTrue(next.notes.first { $0.id == id }?.title.hasPrefix("Recovered note") == true)
        XCTAssertTrue(save(s, id, "clearance"), "or, with the app left open, saved under its own title")
        XCTAssertEqual(Set(NotesStore(directory: root).notes.map(\.title)), ["old", "clearance"])
    }

    /// storage-2: a note thrown away while the index is blocked stays away, even once it was listed as recovered.
    func testANoteThrownAwayWhileTheIndexIsBlockedDoesNotComeBack() throws {
        let index = root.appendingPathComponent("index.json")
        let damaged = Data("[{\"id\":".utf8)
        try damaged.write(to: index)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: index.path)
        let s = NotesStore(directory: root)
        let id = NotesStore.newID()
        XCTAssertFalse(save(s, id, "scratch"))
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: index.path)
        s.retry()
        XCTAssertEqual(s.notes.map(\.id), [id], "setup: listed as recovered")

        s.discardUnlisted(id)

        XCTAssertTrue(s.notes.isEmpty)
        XCTAssertTrue(NotesStore(directory: root).notes.isEmpty)
    }

    /// data-2 for notes
    func testADamagedNotesIndexLosesNoInk() throws {
        let s = NotesStore(directory: root)
        let a = NotesStore.newID(), b = NotesStore.newID()
        XCTAssertTrue(save(s, a, "A") && save(s, b, "B"))
        let index = root.appendingPathComponent("index.json")
        var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [[String: Any]])
        let bad = try XCTUnwrap(rows.firstIndex { $0["id"] as? String == b })
        rows[bad]["title"] = nil
        try JSONSerialization.data(withJSONObject: rows).write(to: index)

        let next = NotesStore(directory: root)
        XCTAssertEqual(Set(next.notes.map(\.id)), [a, b])
        XCTAssertEqual(next.notes.first { $0.id == a }?.title, "A")
        XCTAssertTrue(next.notes.first { $0.id == b }?.title.hasPrefix("Recovered note") == true)
        XCTAssertNotNil(next.loadProblem)
        XCTAssertTrue(save(next, NotesStore.newID(), "C"))
        XCTAssertEqual(asides("index").count, 1)
        XCTAssertEqual(NotesStore(directory: root).notes.count, 3)
    }

    func testADeletedNoteIsNotFoundAgain() {
        let s = NotesStore(directory: root)
        let id = NotesStore.newID()
        XCTAssertTrue(save(s, id, "A"))
        XCTAssertTrue(s.delete(s.notes[0]))
        // The ink outlives the delete, as it would if the app were closed half way through one.
        try? Data("ink".utf8).write(to: root.appendingPathComponent("\(id).drawing"))
        XCTAssertTrue(NotesStore(directory: root).notes.isEmpty)
    }

    func testInkThatWouldNotOpenIsKeptBeforeTheNoteIsWritten() throws {
        let s = NotesStore(directory: root)
        let id = NotesStore.newID()
        XCTAssertTrue(save(s, id, "A", ink: "damaged"))
        XCTAssertTrue(s.keepUnreadableInk(id))
        XCTAssertTrue(save(s, id, "A", ink: "new"))
        let kept = try XCTUnwrap(asides(id).first)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(kept)), Data("damaged".utf8))
        XCTAssertEqual(NotesStore(directory: root).notes.count, 1, "the kept file is not listed as a note")
    }

    // MARK: account

    private let keychain = KeychainBox(service: "com.flycommsight.atctranscribe.account")
    private let snapshot = AccountSnapshot(
        user: AccountUser(id: "u", email: "pilot@example.com", name: nil, emailVerified: true,
                          createdAt: Date(timeIntervalSince1970: 0)),
        entitlement: AccountEntitlement(tier: "none", active: false, status: nil, trialing: false,
                                        trialDaysLeft: nil, currentPeriodEnd: nil,
                                        cancelAtPeriodEnd: false, source: nil))

    /// data-12: the reply lands after the pilot signed out.
    func testALateRefreshDoesNotSignThePilotBackIn() async throws {
        // The token below is evidence for the launch back-fill, so the store built here writes
        // "registered" to this simulator's real latch. Declared first so that it runs last.
        defer { RegistrationLatch.resetDeviceForTests() }
        AccountStore().clearLocalCredential()
        keychain.set("session-token", string: "old")
        try XCTSkipIf(keychain.string("session-token") == nil, "no keychain on this host")
        var signOut: () -> Void = {}
        let reply = snapshot
        let store = AccountStore(fetchAccount: { _ in await MainActor.run { signOut() }; return reply })
        signOut = { store.clearLocalCredential() }

        await store.refresh()

        XCTAssertFalse(store.isSignedIn)
        XCTAssertNil(keychain.data("account-snapshot"), "nor is the name kept on the device")
    }

    /// data-12, the other way round: a late no for an old session leaves the new one alone.
    func testALateRefusalOfAnOldSessionKeepsTheNewOne() async throws {
        defer { RegistrationLatch.resetDeviceForTests() }      // as above; runs after the defer below
        AccountStore().clearLocalCredential()
        defer { AccountStore().clearLocalCredential() }
        keychain.set("session-token", string: "old")
        try XCTSkipIf(keychain.string("session-token") == nil, "no keychain on this host")
        let box = keychain
        let store = AccountStore(fetchAccount: { _ in
            box.set("session-token", string: "new")
            throw AccountError.unauthorized
        })
        await store.refresh()
        XCTAssertEqual(keychain.string("session-token"), "new")
    }

    // MARK: nav data

    /// data-7, parse-10: a good cycle that could not be written waits for the next launch.
    func testAStagedCycleSurvivesAFailedInstall() throws {
        defer {
            lock(NavDataUpdate.directory, false)
            NavDataUpdate.removeStaged(.cifp)
            NavDataUpdate.revertToBundled(.cifp)
            CIFP.reopenForTests(); Airways.reopenForTests()
        }
        try fm.createDirectory(at: NavDataUpdate.stagedDirectory, withIntermediateDirectories: true)
        NavDataUpdate.removeStaged(.cifp)
        try makeCIFP(at: NavDataUpdate.stagedURL(.cifp, cycle: "2699"))

        lock(NavDataUpdate.directory)
        XCTAssertEqual(NavDataUpdate.install(from: NavDataUpdate.stagedURL(.cifp, cycle: "2699"), as: .cifp), .storage)
        XCTAssertEqual(NavDataUpdate.activateStagedIfDue(), [])
        XCTAssertEqual(NavDataUpdate.stagedCycle(.cifp), "2699", "still waiting")

        lock(NavDataUpdate.directory, false)
        XCTAssertEqual(NavDataUpdate.activateStagedIfDue(), [.cifp])
        XCTAssertNil(NavDataUpdate.stagedCycle(.cifp))
        let left = try fm.contentsOfDirectory(atPath: NavDataUpdate.directory.path)
        XCTAssertFalse(left.contains { $0.hasSuffix(".incoming") })
    }

    /// The smallest database `NavDataUpdate.verify` accepts, in force since yesterday.
    private func makeCIFP(at url: URL) throws {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        let yesterday = f.string(from: Date().addingTimeInterval(-86_400))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
        CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE procedure(id INTEGER PRIMARY KEY, airport TEXT, kind TEXT, ident TEXT,
                               name TEXT, runway TEXT, transition TEXT);
        CREATE TABLE leg(procedure_id INTEGER, seq INTEGER, fix TEXT, wp_desc TEXT);
        INSERT INTO meta VALUES('cycle','2699');
        INSERT INTO meta VALUES('effective','\(yesterday)');
        INSERT INTO procedure VALUES(1,'KBOS','IAP','H33LX','RNAV X RWY 33L','33L','');
        INSERT INTO leg VALUES(1,10,'SHUSH','E  F');
        INSERT INTO leg VALUES(1,20,'RW33L','GY M');
        """, nil, nil, nil), SQLITE_OK)
    }
}
