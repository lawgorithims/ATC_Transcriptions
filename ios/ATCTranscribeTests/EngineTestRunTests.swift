import XCTest
@testable import ATCTranscribe

/// The runs of a day at the airplane (`EngineTestView`), what is checked before them, and the words about their recordings.
final class EngineTestRunTests: XCTestCase {
    private let lycoming = PowerplantSpec(engineCount: 1, cylinders: 4, propBlades: 2, gearRatio: 1, rpmMin: 600, rpmMax: 2_700)
    private let twin = PowerplantSpec(engineCount: 2, cylinders: 4, propBlades: 2, gearRatio: 1, rpmMin: 600, rpmMax: 2_700)

    // MARK: the runs

    /// The page with the steps is gone while the run is recorded: only the line above the engine screen says the order then.
    func testTheMagsHaveTheSameOrderOnThePageAndWhileItRuns() {
        for run in EngineTestRun.allCases where run.isMagCheck {
            let order = run == .secondPlace ? "RIGHT, BOTH, LEFT, BOTH" : "LEFT, BOTH, RIGHT, BOTH"
            XCTAssertTrue(run.steps(lycoming)[2].contains(order), run.rawValue)
            XCTAssertEqual(run.reminder(lycoming), "In this order: BOTH, \(order).")
        }
    }

    /// The listener finds the RPM of either engine, and cannot say which.
    func testATwinIsToldWhatTheOtherEngineDoes() {
        XCTAssertTrue(EngineTestRun.steady.steps(twin)[0].contains("Both engines at the same RPM"))
        XCTAssertTrue(EngineTestRun.steady.reminder(twin).hasPrefix("Both engines: 1000 RPM"))
        XCTAssertTrue(EngineTestRun.usualPlace.steps(twin)[1].hasPrefix("One engine at idle. The other one: switch on BOTH, run-up RPM."))
        XCTAssertFalse((EngineTestRun.steady.steps(lycoming) + EngineTestRun.usualPlace.steps(lycoming)).contains { $0.contains("ngines") || $0.contains("One engine") })
    }

    func testADieselHasNoMagsToCheck() {
        let diesel = PowerplantSpec(cylinders: 4, propBlades: 3, gearRatio: 0.59, rpmMin: 800, rpmMax: 3_880, ignition: .diesel, propeller: .constantSpeed)
        XCTAssertEqual(EngineTestRun.atTheAirplane(diesel), [.steady, .engineOff])
        XCTAssertEqual(EngineTestRun.atTheAirplane(lycoming), [.steady, .usualPlace, .secondPlace, .thirdPlace, .engineOff])
        XCTAssertFalse(EngineTestRun.steady.steps(diesel).contains { $0.contains("BOTH") })
        XCTAssertTrue(EngineTestRun.steady.steps(lycoming).contains { $0.contains("switch on BOTH") })
    }

    func testTheRPMFitsTheEngine() {
        XCTAssertEqual([0.37, 0.445, 0.555].map { EngineTestRun.rpm($0, lycoming) }, ["1000 RPM", "1200 RPM", "1500 RPM"])
        let rotax = PowerplantSpec(engineCount: 1, cylinders: 4, propBlades: 3, gearRatio: 1 / 2.43, rpmMin: 1_400, rpmMax: 5_800)
        XCTAssertEqual(EngineTestRun.rpm(0.37, rotax), "2150 RPM (900 at the prop)")
    }

    /// Shown over the list, so that a wrong number is noticed before the engine runs.
    func testTheEngineInOneLine() {
        XCTAssertEqual(EngineTestRun.summary(lycoming), "4 cylinders, 2 blades, direct drive, redline 2700 RPM")
        XCTAssertEqual(EngineTestRun.summary(twin), "2 engines, each 4 cylinders, 2 blades, direct drive, redline 2700 RPM")
        let rotax = PowerplantSpec(engineCount: 1, cylinders: 4, propBlades: 3, gearRatio: 1 / 2.43, rpmMin: 1_400, rpmMax: 5_800, ignition: .electronic)
        XCTAssertEqual(EngineTestRun.summary(rotax), "4 cylinders, 3 blades, geared 0.412, redline 5800 RPM. Ignition: two electronic")
    }

    /// Never a guess between two, and never another one than the filed one: with another engine's numbers every reading is wrong.
    @MainActor
    func testWhichAirplane() {
        let practice = EngineTestView.practice
        XCTAssertEqual(practice.powerplant?.isValid, true)
        func a(_ callsign: String, isDescribed: Bool = true, isHelicopter: Bool = false) -> AircraftProfile {
            var a = airplane(callsign)
            a.powerplant = isDescribed ? lycoming : nil
            a.isRotorcraft = isHelicopter ? true : nil
            return a
        }
        let one = a("ONE"), two = a("TWO"), bare = a("BARE", isDescribed: false), helicopter = a("HELI", isHelicopter: true)
        func pick(_ hangar: [AircraftProfile], filed: AircraftProfile? = nil, chosen: AircraftProfile? = nil) -> String? {
            EngineTestView.airplane(chosen: chosen?.id, filed: filed, hangar: hangar)?.callsign
        }
        XCTAssertNil(pick([]))
        XCTAssertEqual(pick([one]), "ONE")
        XCTAssertNil(pick([one, two]))
        XCTAssertEqual(pick([one, two], filed: two), "TWO")
        XCTAssertEqual(pick([one, two], filed: two, chosen: one), "ONE")
        XCTAssertEqual(pick([one, bare], filed: bare), "BARE", "the page then says that its engine is not described")
        XCTAssertNil(pick([one, bare]))
        XCTAssertEqual(pick([bare]), "BARE")
        XCTAssertEqual(pick([one, two], filed: two, chosen: practice), "PRACTICE")
        XCTAssertEqual(pick([], chosen: practice), "PRACTICE")
        XCTAssertEqual(pick([one], chosen: two), "ONE", "the chosen one was deleted")
        XCTAssertNil(pick([helicopter]), "it has no mag check")
        XCTAssertNil(pick([one, two, helicopter], filed: helicopter))
        XCTAssertEqual(EngineTestView.airplanes([one, helicopter, bare]).map(\.callsign), ["ONE", "BARE", "PRACTICE"])
    }

    func testARunCountsOnlyWithAUsableRecording() throws {
        typealias Q = EngineRecording.Quality
        let good = Q(windows: 60, tooLoud: 0, heard: 58, peak: 0.3)
        XCTAssertEqual(state(.steady, []), .open)
        XCTAssertEqual(state(.steady, [try made(.usualPlace, good, hasResult: true)]), .open, "another run")
        XCTAssertEqual(state(.steady, [try made(.steady, good)]), .done("2:30 recorded"))
        // Too short: most of the steps are missing.
        XCTAssertEqual(state(.steady, [try made(.steady, good, seconds: 16)]), .again("Only 0:16 long. This run takes about 3 minutes."))
        XCTAssertEqual(state(.home, [try made(.home, good, seconds: 4)]), .again("Only 0:04 long. This run takes about 1 minute."))
        XCTAssertEqual(state(.engineOff, [try made(.engineOff, good, seconds: 3)]), .again("Only 0:03 long. This run takes about 10 seconds."))
        XCTAssertEqual(state(.usualPlace, [try made(.usualPlace, good, hasResult: true, seconds: 31)]), .done("0:31 recorded"), "a result is all it needs")
        // Not of use: say why.
        for (q, why) in [(Q(windows: 60, tooLoud: 20, heard: 50, peak: 1), "Too loud"), (Q(windows: 60, tooLoud: 0, heard: 0, peak: 0.003), "Very quiet"),
                         (Q(windows: 60, tooLoud: 0, heard: 0, peak: 0), "Silent"), (Q(windows: 60, tooLoud: 0, heard: 9, peak: 0.3), "The sound level is good, but")] {
            guard case .again(let text) = state(.steady, [try made(.steady, q)]) else { XCTFail(why); continue }
            XCTAssertTrue(text.hasPrefix(why), text)
        }
        XCTAssertEqual(state(.steady, [try made(.steady, nil)]), .again("The app was closed in the middle of it."))
        // A mag check needs its result, and a good one is not lost by a bad one after it.
        let stopped = try made(.usualPlace, good), whole = try made(.usualPlace, good, hasResult: true)
        XCTAssertEqual(state(.usualPlace, [stopped]), .again("The check was ended before its result."))
        XCTAssertEqual(state(.usualPlace, [stopped, whole]), .done("2:30 recorded"))
        // The throttle moved, and the result says to run the check again. Without a last BOTH it says that the drops can count.
        for (closing, isGood) in [("differs(1700.0)", false), ("notHeard", true), ("back", true)] {
            XCTAssertEqual(state(.usualPlace, [try made(.usualPlace, good, hasResult: true, closing: closing)]),
                           isGood ? .done("2:30 recorded") : .again("BOTH was not the same after the last mag. Do the check again."), closing)
        }
        // With the engine off it is quiet, and at home there is none.
        let quiet = Q(windows: 12, tooLoud: 0, heard: 0, peak: 0.002)
        XCTAssertEqual(state(.engineOff, [try made(.engineOff, quiet)]), .done("2:30 recorded"))
        XCTAssertEqual(state(.home, [try made(.home, .init(windows: 12, tooLoud: 0, heard: 0, peak: 0.05))]), .done("2:30 recorded"))
        XCTAssertEqual(state(.home, [try made(.home, quiet)]), .again("Very quiet, even with the clap. Is the microphone covered?"))
        guard case .again = state(.home, [try made(.home, Q(windows: 12, tooLoud: 0, heard: 0, peak: 0))]) else { return XCTFail("silent") }
        // Each day at the airplane is a series of its own. The rehearsal stays done.
        let lastWeek = Date(timeIntervalSinceNow: -7 * 86_400)
        XCTAssertEqual(state(.steady, [try made(.steady, good, started: lastWeek)]), .open)
        XCTAssertEqual(state(.home, [try made(.home, good, started: lastWeek)]), .done("2:30 recorded"))
        // So is each airplane: neither the rehearsal of the same morning nor the airplane before counts for this one.
        for (tail, type) in [("PRACTICE", "C172"), ("N67890", "PA28"), ("N12345", "PA28"), ("", "C172")] {
            for run in EngineTestRun.atTheAirplane(lycoming) {
                let other = try made(run, good, hasResult: true, callsign: tail, type: type)
                XCTAssertEqual(state(run, [other]), .open, "\(run.rawValue) of \(tail) \(type)")
                XCTAssertEqual(run.state([other], of: airplane(tail, type)), .done("2:30 recorded"))
            }
            XCTAssertEqual(state(.home, [try made(.home, good, callsign: tail, type: type)]), .done("2:30 recorded"), "the device is the same")
        }
        // A tail number that was corrected between two runs is no new airplane.
        var mine = airplane("N12345")
        let run = try made(.steady, good, id: mine.id)
        mine.callsign = "N12354"
        XCTAssertEqual(EngineTestRun.steady.state([run], of: mine), .done("2:30 recorded"))
        XCTAssertEqual(EngineTestRun.steady.state([run], of: airplane("N12354")), .open)
        let loud = Q(windows: 60, tooLoud: 40, heard: 50, peak: 1)
        XCTAssertEqual(state(.steady, [try made(.steady, loud), try made(.steady, good, callsign: "PRACTICE")]), .again(EngineRecordingWords.quality(loud)), "a good rehearsal hides nothing")
    }

    private func airplane(_ callsign: String = "N12345", _ type: String = "C172") -> AircraftProfile {
        var a = AircraftProfile()
        a.callsign = callsign
        a.type = type
        return a
    }

    private func state(_ run: EngineTestRun, _ recordings: [EngineRecording]) -> EngineTestRun.State { run.state(recordings, of: airplane()) }

    /// A recording as `EngineRecorder` leaves it. `quality` nil: the app was ended in the middle.
    private func made(_ run: EngineTestRun, _ quality: EngineRecording.Quality?, hasResult: Bool = false, closing: String? = "back", seconds: UInt64 = 150,
                      started: Date = Date(), callsign: String = "N12345", type: String = "C172", id: UUID = UUID(), engine: PowerplantSpec? = nil) throws -> EngineRecording {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let e = EngineRecording.encoder(), newline = Data("\n".utf8)
        var h = EngineRecording.Header()
        h.rate = 48_000; h.started = started; h.kind = run.isMagCheck ? .magCheck : .sound; h.about = ["run": run.rawValue, "aircraft": id.uuidString]
        h.powerplant = engine ?? lycoming
        h.callsign = callsign; h.type = type
        var log = try e.encode(h) + newline
        if hasResult { log += try e.encode(EngineRecording.Event(event: .result, verdict: "Within limits", left: [1_800, 1_700], right: [1_810, 1_710], both: 1_810, closing: closing)) + newline }
        if let quality { log += try e.encode(EngineRecording.Event(event: .end, quality: quality)) + newline }
        try log.write(to: folder.appendingPathComponent(EngineRecording.logName))
        let sound = folder.appendingPathComponent(EngineRecording.soundName)
        try Data().write(to: sound)
        let file = try FileHandle(forWritingTo: sound)
        try file.truncate(atOffset: UInt64(EngineRecording.soundHeaderBytes) + seconds * 2 * 48_000)       // takes no space
        try file.close()
        return try XCTUnwrap(EngineRecording(folder))
    }

    /// At home and with the engine off there is no engine to be heard. The list said in orange that it was hardly heard, under a run that counts.
    func testARunWithoutAnEngineIsNotBlamedForIt() throws {
        typealias Q = EngineRecording.Quality
        let noEngine = Q(windows: 20, tooLoud: 5, heard: 0, peak: 0.3)
        for run in [EngineTestRun.home, .engineOff] {
            let r = try made(run, noEngine)
            XCTAssertTrue(try XCTUnwrap(EngineRecordingWords.sound(r)).isGood, run.rawValue)
            XCTAssertEqual(EngineRecordingWords.sound(r)?.text, "The sound was recorded.")
            guard case .done = state(run, [r]) else { return XCTFail("\(run.rawValue): \(state(run, [r]))") }
            XCTAssertFalse(try XCTUnwrap(EngineRecordingWords.sound(made(run, Q(windows: 20)))).isGood, "zeros are no recording")
        }
        let quiet = Q(windows: 20, tooLoud: 0, heard: 0, peak: 0.004)
        XCTAssertFalse(try XCTUnwrap(EngineRecordingWords.sound(made(.home, quiet))).isGood, "the clap is missing")
        XCTAssertTrue(try XCTUnwrap(EngineRecordingWords.sound(made(.engineOff, quiet))).isGood, "a quiet cabin is what it is there for")
        for run in EngineTestRun.allCases where run.needsEngine {
            XCTAssertEqual(EngineRecordingWords.sound(try made(run, noEngine))?.isGood, false, run.rawValue)
            XCTAssertEqual(EngineRecordingWords.sound(try made(run, noEngine))?.text, EngineRecordingWords.quality(noEngine))
        }
        XCTAssertNil(EngineRecordingWords.sound(try made(.home, nil)), "cut short: the list has its own words for that")
    }

    // MARK: is the device ready?

    /// It says only what stops a run (`ListenerPowerPolicy`): a low battery does not.
    func testWhatSpoilsARecordingIsSaidBefore() {
        let ready = EngineReadyCheck(microphone: .granted, freeBytes: 14_000_000_000)
        func problem(_ change: (inout EngineReadyCheck) -> Void) -> String { var r = ready; change(&r); return r.problems.joined() }
        XCTAssertEqual(problem { _ in }, "")
        XCTAssertEqual(problem { $0.power.batteryLevel = 0.1; $0.power.lowPowerMode = true }, "")
        XCTAssertTrue(problem { $0.power.thermal = .serious }.contains("too hot"))
        XCTAssertEqual(problem { $0.microphone = .denied }, "Obelisk is not allowed to use the microphone. You can allow it in this device's Settings app.")
        XCTAssertEqual(problem { $0.microphone = .undetermined }, "Obelisk is not allowed to use the microphone yet.")
        XCTAssertTrue(problem { $0.freeBytes = 900_000_000 }.contains("1 GB"))
        XCTAssertEqual(problem { $0.freeBytes = nil }, "", "nobody knows")
    }

    // MARK: words of the recordings

    func testNotesReadAsSentences() throws {
        var r = try made(.usualPlace, .init(windows: 60, tooLoud: 0, heard: 58, peak: 0.3), hasResult: true)
        XCTAssertNil(EngineRecordingWords.notes(r))
        XCTAssertEqual(EngineRecordingWords.tachQuestion(r), "BOTH was 1810 RPM. Did your tach show about that?", "the number that the check asked about")
        XCTAssertEqual(EngineRecordingWords.line(r), "Mag check, same place, 2:30, " + EngineRecordingWords.size(r.bytes))
        r.notes = .init(tachAgrees: false, tachBoth: 1_750, place: .lap, switchFollowed: .yes, rough: .left, text: "Gusty")
        XCTAssertEqual(EngineRecordingWords.notes(r), "Lap or kneeboard. Tach showed 1750. Switch as tapped. Rough on LEFT. Gusty")
        XCTAssertNil(EngineRecordingWords.withoutNotes([r]))
        // Answered under the result: the place is still open, and it is what the three mag checks differ in.
        r.notes = .init(tachAgrees: true)
        XCTAssertEqual(EngineRecordingWords.notes(r), "Place: not noted yet. Tach agrees")
        XCTAssertEqual(EngineRecordingWords.withoutNotes([r]), "1 still needs notes. Add them once the engine is off.")
        r.notes.rough = .both
        XCTAssertEqual(EngineRecordingWords.notes(r), "Place: not noted yet. Tach agrees. Rough on both mags")
        XCTAssertEqual(EngineRecordingWords.withoutNotes([r, try made(.steady, nil)]), "2 still need notes. Add them once the engine is off.")
        // Of a twin, also which engine.
        var t = try made(.usualPlace, nil, engine: twin)
        t.notes = .init(place: .seat)
        XCTAssertEqual(EngineRecordingWords.notes(t), "Seat or floor. Which engine: not noted yet")
        XCTAssertTrue(EngineRecordingWords.needsNotes(t))
        t.notes.engine = .right
        XCTAssertEqual(EngineRecordingWords.notes(t), "Seat or floor. Right engine")
        XCTAssertFalse(EngineRecordingWords.needsNotes(t))
        XCTAssertEqual([42, 72, 3_723].map(EngineRecordingWords.clock), ["0:42", "1:12", "1:02:03"])
        // What the tach showed is the one number that nobody can find out later.
        for text in ["1800", "1,800", "1800 ", " 1 800 RPM", "1.800"] { XCTAssertEqual(EngineRecordingWords.number(text), 1_800, text) }
        for text in ["", "RPM", "about right"] { XCTAssertNil(EngineRecordingWords.number(text), text) }
    }
}
