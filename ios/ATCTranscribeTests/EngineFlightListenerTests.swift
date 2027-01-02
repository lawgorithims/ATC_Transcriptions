import XCTest
@testable import ATCTranscribe

/// The listener on whole simulated flights (`EngineSim.swift`): when it opens the microphone, what it does with the audio session, how it
/// shares the sound with the screens, and that a stopped cylinder reaches the pilot.
@MainActor
final class EngineFlightListenerTests: XCTestCase {
    private var folder = FileManager.default.temporaryDirectory

    override func setUp() async throws {
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("EngineFlightListenerTests-\(UUID().uuidString)", isDirectory: true)
        folder = place
        addTeardownBlock { try? FileManager.default.removeItem(at: place) }
    }

    /// In cruise, with the listener as it is when the app starts.
    private func cockpit(_ kind: SimEngine.Kind = SimEngine.o360, seed: UInt64 = 1, mode: EngineFlightMode = .notices, log: EngineFlightLog? = nil,
                         isTwin: Bool = false, recorder: EngineRecorder? = nil) -> SimCockpit {
        let engine = SimEngine(kind, seed: seed, rpm: 0.87 * Double(kind.spec.rpmMax)), other = isTwin ? SimEngine(kind, seed: seed + 500, rpm: engine.rpm) : nil
        for e in [engine, other] { e?.power = 0.7; e?.wind = 0.6 }
        let c = SimCockpit(engine, other: other, flight: .forTests(folder, mode: mode, log: log), recorder: recorder)
        addTeardownBlock { @MainActor in c.listener.shutdown() }
        c.listener.tick()
        return c
    }

    private func looks(_ c: SimCockpit) -> Int { c.listener.flight.current.map { _ in c.listener.flight.keep() }; return c.listener.flight.current?.looks ?? 0 }

    // MARK: when the microphone is open

    func testOnTheGroundAndSwitchedOffTheMicrophoneStaysOff() {
        let c = cockpit(mode: .list)
        c.run(5 * 60)
        XCTAssertEqual(c.mic.starts, 0, "it stands on the ground")
        XCTAssertEqual(c.listener.tickInterval, EngineListener.quietTick, "and it waits for a flight")
        let off = cockpit(mode: .off)
        off.engineListenerConditions = SimCockpit.cruise
        off.run(5 * 60)
        XCTAssertEqual(off.mic.starts, 0)
        XCTAssertEqual(off.listener.tickInterval, 0, "nothing runs at all")
        XCTAssertEqual(off.listener.status, .off)
    }

    func testTheQuestionForTheMicrophoneComesWithTheSwitch() {
        let c = cockpit(mode: .off)
        c.listener.setFlightMode(.list)
        XCTAssertEqual(c.mic.asked, 1)
        c.listener.setFlightMode(.off)
        XCTAssertEqual(c.mic.asked, 1)
        XCTAssertEqual(c.listener.tickInterval, 0)
    }

    /// The battery: 20 minutes of cruise at a steady RPM, after it has learned that RPM.
    func testItListensForLessThanHalfOfTheTime() {
        let c = cockpit(seed: 11)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(10 * 60)
        let before = c.mic.openSeconds, starts = c.mic.starts
        c.run(20 * 60)
        XCTAssertLessThan((c.mic.openSeconds - before) / 1_200, 0.5)
        XCTAssertGreaterThan((c.mic.openSeconds - before) / 1_200, 0.2, "but it does listen")
        XCTAssertGreaterThan(c.mic.starts - starts, EngineListener.maxMicStarts, "each pause is a start, and none of them counts as a failure")
        XCTAssertEqual(c.listener.displayRevision, 1, "no screen is open, so nothing is drawn")
        XCTAssertGreaterThan(looks(c), 40)
    }

    /// A headset clicks each time that the session begins or ends, so it stays while the flight lasts.
    func testTheAudioSessionStaysForTheFlight() {
        let c = cockpit(seed: 12)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60) { c.mic.isRunning }
        XCTAssertTrue(c.mic.isRunning)
        c.run(10 * 60) { !c.mic.isRunning }
        XCTAssertFalse(c.mic.isRunning, "a pause")
        XCTAssertTrue(c.mic.sessionIsActive)
        let starts = c.mic.starts
        c.run(4 * 60)
        XCTAssertGreaterThan(c.mic.starts, starts + 3)
        XCTAssertEqual(c.mic.releases, 0, "one click at the start of the flight, and no other")
        c.listener.setForeground(false)
        XCTAssertFalse(c.mic.sessionIsActive, "not while another app is in front")
        c.listener.setForeground(true)
        c.run(60) { c.mic.isRunning }
        c.engineListenerConditions = SimCockpit.parked
        c.run(70)
        XCTAssertFalse(c.mic.isRunning)
        XCTAssertFalse(c.mic.sessionIsActive, "nor after the landing")
        let last = c.mic.starts
        c.run(5 * 60)
        XCTAssertEqual(c.mic.starts, last)
        XCTAssertFalse(c.device.isSensing, "and nobody asks for the motion sensor")
    }

    /// The listener goes between two looks: nobody else would give the session back.
    func testTheAudioSessionEndsWithTheListener() {
        let c = cockpit(seed: 31)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60) { c.mic.isRunning }
        c.run(60) { !c.mic.isRunning }
        XCTAssertTrue(c.mic.sessionIsActive)
        c.listener.shutdown()
        XCTAssertFalse(c.mic.sessionIsActive)
    }

    /// Another airplane is filed, and nobody has described its engine. What was learned from the first one is nothing to compare it with.
    func testAnotherFiledAirplaneIsNotListenedTo() {
        let c = cockpit(seed: 32)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60)
        XCTAssertTrue(c.listener.flight.isWatching)
        c.filesAnother = true
        c.run(30)
        XCTAssertFalse(c.listener.flight.isWatching)
        XCTAssertFalse(c.mic.isRunning)
        c.run(60)
        XCTAssertEqual(c.listener.flight.banner, .silent(.undescribed), "and the pilot is told")
    }

    /// The list of the last flight is on the screen, and the pilot switches the whole thing off. Then there is nothing more to say, and not in the next flight either.
    func testSwitchedOffAfterTheLandingItIsQuiet() {
        let c = cockpit(seed: 33), flight = c.listener.flight
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60)
        flight.take(EngineMoment(date: c.device.now, at: 50, kind: .changed, isSure: true, rpm: 2_400, usualRPM: 2_400), now: c.device.now.timeIntervalSinceReferenceDate)
        c.engineListenerConditions = SimCockpit.parked
        c.run(70)
        guard case .landed = flight.banner else { return XCTFail("\(String(describing: flight.banner))") }
        c.listener.setFlightMode(.off)
        XCTAssertNil(flight.banner)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60)
        XCTAssertNil(flight.banner)
        XCTAssertFalse(flight.reports.contains(where: \.isUnread))
    }

    func testLiveTranscriptionGoesFirst() {
        let c = cockpit(seed: 13)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60) { c.mic.isRunning }
        c.engineListenerMicBusy = true
        c.run(1)
        XCTAssertFalse(c.mic.isRunning)
        let starts = c.mic.starts
        c.run(60)
        XCTAssertEqual(c.mic.starts, starts, "it does not open the microphone under the transcription")
        XCTAssertTrue(c.mic.sessionIsActive, "the session is the other one's now")
        XCTAssertTrue(c.listener.flight.isWatching, "the flight goes on")
        c.engineListenerMicBusy = false
        c.run(20) { c.mic.isRunning }
        XCTAssertTrue(c.mic.isRunning)
    }

    func testALowBatteryStopsIt() {
        let c = cockpit(seed: 14)
        c.engineListenerConditions = SimCockpit.cruise
        c.device.inputs.batteryLevel = 0.19
        c.run(60)
        XCTAssertEqual(c.mic.starts, 0)
        XCTAssertEqual(c.listener.status, .paused(.lowBattery), "between two looks the card says it too")
        c.device.inputs.charging = true
        c.run(20) { c.mic.isRunning }
        XCTAssertTrue(c.mic.isRunning)
    }

    func testAMicrophoneThatStopsIsStartedAgain() {
        let c = cockpit(seed: 15)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(3 * 60)
        let before = looks(c)
        XCTAssertGreaterThan(before, 0)
        for _ in 0..<5 {
            c.run(120) { c.mic.isRunning }
            c.run(3)
            c.mic.die()
            c.run(2)
        }
        c.run(120)
        XCTAssertGreaterThan(looks(c), before + 2)
        XCTAssertTrue(c.listener.status == .waiting || c.listener.status == .listening, "\(c.listener.status)")
    }

    func testATwinIsNotListenedTo() {
        let c = cockpit(seed: 16, isTwin: true)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(3 * 60)
        XCTAssertEqual(c.mic.starts, 0)
        XCTAssertNil(c.listener.flight.stage)
        XCTAssertEqual(c.listener.flight.banner, .silent(.twin), "the pilot has chosen to be warned")
    }

    // MARK: with a screen open

    func testTheSoundScreenAndTheWatchShareTheSound() {
        let c = cockpit(seed: 17)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(3 * 60)
        let before = looks(c)
        XCTAssertGreaterThan(before, 0)
        c.listener.beginWatching(c.aircraft)
        let starts = c.mic.starts
        c.run(3 * 60)
        XCTAssertEqual(c.mic.starts, starts, "it stays open for the screen")
        XCTAssertTrue(c.mic.isRunning)
        XCTAssertGreaterThan(c.listener.displayRevision, 250, "the picture moves twice a second")
        XCTAssertGreaterThan(looks(c), before + 5)
        c.listener.endWatching()
        c.run(10 * 60) { !c.mic.isRunning }
        XCTAssertFalse(c.mic.isRunning)
    }

    /// A sheet that was left open must not make it deaf. There are no buttons on it in the air, so nobody checks the mags there.
    func testAnOpenMagCheckDoesNotMakeItDeaf() {
        let c = cockpit(seed: 18)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(3 * 60)
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        let before = looks(c)
        XCTAssertGreaterThan(before, 0)
        c.run(3 * 60)
        XCTAssertGreaterThan(looks(c), before + 3)
        c.listener.endMagCheck()
        XCTAssertTrue(c.listener.flight.isWatching)
    }

    /// The pilot closed the page of a test run in the air, or never came back to it. What is heard in the flight is not recorded.
    func testAClosedTestRunRecordsNothing() {
        let place = folder.appendingPathComponent("recordings", isDirectory: true)
        let rec = EngineRecorder(directory: place, minFreeBytes: 1, always: true), c = cockpit(seed: 23, recorder: rec)
        c.engineListenerConditions = SimCockpit.cruise
        rec.run = "1 steady engine"
        c.listener.beginWatching(c.aircraft)
        c.run(60)
        XCTAssertNotNil(c.listener.recordedSeconds)
        c.listener.endWatching()
        XCTAssertNil(rec.run)
        c.run(5 * 60)
        XCTAssertNil(c.listener.recordedSeconds)
        XCTAssertGreaterThan(looks(c), 10, "the watch goes on")
        XCTAssertEqual(EngineRecording.all(in: place).count, 1)
    }

    // MARK: when nothing listens

    func testLiveTranscriptionThatStaysIsSaid() {
        let c = cockpit(seed: 24)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(3 * 60)
        c.engineListenerMicBusy = true
        c.run(3 * 60) { c.listener.flight.banner != nil }
        XCTAssertEqual(c.listener.flight.banner, .silent(.deaf(.busy)))
        c.engineListenerMicBusy = false
        c.run(60) { c.listener.flight.banner == nil }
        XCTAssertNil(c.listener.flight.banner)
        XCTAssertEqual(c.listener.flight.current?.gaps.map(\.why), [.busy])
    }

    func testAMicrophoneThatDoesNotStartIsSaid() {
        let c = cockpit(seed: 25)
        c.mic.refusal = "No."
        c.engineListenerConditions = SimCockpit.cruise
        c.run(4 * 60) { c.listener.flight.banner != nil }
        XCTAssertEqual(c.listener.flight.banner, .silent(.deaf(.microphone)))
    }

    /// It starts each time and dies after some seconds, before a look is complete. No start fails, so nothing else tells.
    func testAMicrophoneThatKeepsStoppingIsSaid() {
        let c = cockpit(seed: 34)
        c.mic.diesAfter = 5
        c.engineListenerConditions = SimCockpit.cruise
        c.run(6 * 60) { c.listener.flight.banner != nil }
        XCTAssertEqual(c.listener.flight.banner, .silent(.deaf(.microphone)))
        c.listener.setForeground(false)
        c.run(60)
        c.listener.setForeground(true)
        c.run(6 * 60) { c.listener.flight.banner == .silent(.deaf(.microphone)) }
        XCTAssertEqual(c.listener.flight.banner, .silent(.deaf(.microphone)), "and after another app it says so again")
        XCTAssertEqual(looks(c), 0)
    }

    /// iOS locks a device that nobody touches, and then nothing listens. On a charger the app prevents that, muted or not: the list after
    /// landing needs the looks as well. On battery the pilot's own setting counts.
    func testTheScreenStaysOnOnlyOnACharger() {
        let c = cockpit(seed: 26), flight = c.listener.flight
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60)
        XCTAssertFalse(c.device.screenStaysOn)
        c.device.inputs.charging = true
        c.run(40)
        XCTAssertTrue(c.device.screenStaysOn)
        flight.muteThisFlight()
        c.run(40)
        XCTAssertTrue(c.device.screenStaysOn)
        c.listener.setFlightMode(.list)
        c.run(40)
        XCTAssertTrue(c.device.screenStaysOn)
        c.device.inputs.charging = false
        c.run(40)
        XCTAssertFalse(c.device.screenStaysOn)
        c.device.inputs.charging = true
        c.run(40)
        XCTAssertTrue(c.device.screenStaysOn)
        c.listener.setForeground(false)
        XCTAssertFalse(c.device.screenStaysOn)
        c.listener.setForeground(true)
        c.engineListenerConditions = SimCockpit.parked
        c.run(70)
        XCTAssertFalse(c.device.screenStaysOn, "after the landing")
        c.listener.isPageOpen = true
        XCTAssertTrue(c.device.screenStaysOn, "the steps of a test run are read while holding the brakes")
        c.run(10)
        XCTAssertTrue(c.device.screenStaysOn)
        c.listener.isPageOpen = false
        XCTAssertFalse(c.device.screenStaysOn)
    }

    /// With no airplane filed, it listens to the only one in the hangar that it can listen to.
    func testWithoutAPlanItListensToTheOnlyAirplane() {
        let c = cockpit(seed: 28)
        c.isFiled = false
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60)
        XCTAssertFalse(c.listener.flight.isWatching)
        XCTAssertEqual(c.mic.starts, 0)
        c.engineListenerOnly = c.aircraft
        c.run(60)
        XCTAssertEqual(c.listener.flight.current?.aircraftID, c.aircraft.id)
        XCTAssertGreaterThan(c.mic.starts, 0)
    }

    /// GPS can be gone for an hour, and a pilot can clear the flight plan. As long as the engine is heard, it is the same flight.
    func testWithoutGPSAndFlightPlanTheFlightGoesOn() {
        let c = cockpit(seed: 27)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(3 * 60)
        let id = c.listener.flight.current?.id
        c.engineListenerConditions = FlightConditions()
        c.isFiled = false
        c.run(25 * 60)
        XCTAssertEqual(c.listener.flight.current?.id, id)
        c.engine.power = 0
        c.engine.rpmTarget = 0
        c.run(20 * 60) { !c.listener.flight.isWatching }
        let r = c.listener.flight.current
        XCTAssertFalse(c.listener.flight.isWatching, "no engine and no speed: it is in a building. \(r?.looks ?? -1) looks, \(r?.heard ?? -1) heard, \(String(describing: c.listener.flight.stage)), \(c.listener.status)")
    }

    /// What stands in the way is on the card before the flight.
    func testTheCardKnowsWhatStandsInTheWay() {
        let c = cockpit(seed: 28)
        XCTAssertNil(c.listener.obstacle)
        c.device.inputs.batteryLevel = 0.15
        XCTAssertEqual(c.listener.obstacle, .lowBattery)
        c.device.inputs.charging = true
        XCTAssertNil(c.listener.obstacle)
        c.device.inputs.lowPowerMode = true
        XCTAssertEqual(c.listener.obstacle, .lowPowerMode)
        XCTAssertEqual(c.mic.starts, 0)
    }

    /// The pilot comes back from another app, and the first start of the microphone fails. That is no broken microphone.
    func testAfterAnotherAppOneStartMayFail() {
        let c = cockpit(seed: 35)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(3 * 60)
        c.listener.setForeground(false)
        c.run(10 * 60)
        c.mic.refusal = "No."
        let starts = c.mic.starts
        c.listener.setForeground(true)
        c.run(60) { c.mic.starts > starts }
        c.mic.refusal = nil
        var isSaid = false
        c.run(3 * 60) { isSaid = isSaid || c.listener.flight.banner != nil; return false }
        XCTAssertFalse(isSaid)
        XCTAssertEqual(c.listener.flight.current?.gaps.map(\.why), [.hidden])
    }

    /// iOS can end the app at any time when it is not in front.
    func testAFlightIsSavedWhenAnotherAppComesToTheFront() throws {
        let c = cockpit(seed: 36)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(8 * 60)
        XCTAssertEqual(EngineFlightStore(directory: folder).load().count, 0)
        c.listener.setForeground(false)
        XCTAssertGreaterThan(try XCTUnwrap(EngineFlightStore(directory: folder).load().first).looks, 10)
    }

    func testAFlightIsSavedWhenTheListenerGoes() throws {
        let c = cockpit(seed: 40)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(8 * 60)
        XCTAssertEqual(EngineFlightStore(directory: folder).load().count, 0)
        c.listener.shutdown()
        XCTAssertGreaterThan(try XCTUnwrap(EngineFlightStore(directory: folder).load().first).looks, 10)
    }

    func testAMicrophoneThatIsGoneUntilTheLandingIsInTheList() {
        let c = cockpit(seed: 37, mode: .list)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(5 * 60)
        c.mic.refusal = "No."
        c.mic.die()
        c.run(20 * 60)
        c.engineListenerConditions = SimCockpit.parked
        c.run(70)
        let gaps = c.listener.flight.reports.first?.gaps ?? []
        XCTAssertEqual(gaps.map(\.why), [.microphone])
        XCTAssertEqual(gaps.first?.seconds ?? 0, 1_200, accuracy: 60)
    }

    /// The app did not run for some seconds, and the sound of that time is lost. A look is never made of what was before and after.
    func testALookHasNoHole() {
        let c = cockpit(seed: 38)
        c.engineListenerConditions = SimCockpit.cruise
        c.run(5 * 60)
        c.run(60) { !c.mic.isRunning }
        c.run(60) { c.mic.isRunning }
        c.run(5)
        let before = looks(c)
        c.isStuck = true
        c.run(20)
        c.isStuck = false
        let seconds = c.run(30) { self.looks(c) > before }
        // What the buffer has kept is the newest sound, and in one piece.
        let kept = Double(EngineCaptureBuffer.defaultCapacity) / PowerplantDSP.sampleRate
        XCTAssertEqual(seconds, EngineLook.seconds - kept, accuracy: 1)
    }

    /// In another place everything sounds different, and the watch has to know it.
    func testAMovedDeviceIsLearnedAnew() {
        for (degrees, stage) in [(40.0, EngineFlightWatch.Stage.learning), (5, .comparing)] {
            let c = cockpit(seed: 39)
            c.device.gravity = SIMD3(0, -0.6, -0.8)
            c.engineListenerConditions = SimCockpit.cruise
            c.run(12 * 60)
            XCTAssertEqual(c.listener.flight.stage, .comparing)
            let a = degrees * .pi / 180
            c.device.gravity = SIMD3(0, -0.6 * cos(a) + 0.8 * sin(a), -0.8 * cos(a) - 0.6 * sin(a))
            c.run(60)
            XCTAssertEqual(c.listener.flight.stage, stage, "turned by \(degrees) degrees")
        }
    }

    // MARK: another sound

    func testAnotherSoundGetsTheSpeaker() {
        let c = cockpit(seed: 19)
        XCTAssertTrue(c.listener.makeRoom(), "nothing is open")
        c.engineListenerConditions = SimCockpit.cruise
        c.run(60) { c.mic.isRunning }
        XCTAssertTrue(c.listener.makeRoom())
        XCTAssertFalse(c.mic.isRunning)
        XCTAssertFalse(c.mic.sessionIsActive, "iOS may keep it quiet as long as the session is there")
        c.run(EngineFlightMonitor.signalLasts - 1)
        XCTAssertFalse(c.mic.isRunning, "not before the sound is over")
        c.run(20) { c.mic.isRunning }
        XCTAssertTrue(c.mic.isRunning)
        for isMagCheck in [false, true] {
            if isMagCheck { c.listener.endWatching(); c.listener.beginMagCheck(c.aircraft) } else { c.listener.beginWatching(c.aircraft) }
            c.run(4)
            let starts = c.mic.starts
            XCTAssertFalse(c.listener.makeRoom(), "somebody is looking at the sound")
            XCTAssertTrue(c.mic.isRunning)
            XCTAssertEqual(c.mic.starts, starts, "and it was not stopped for a moment")
        }
    }

    /// The flight begins in the very moment in which the speaker is needed.
    func testAFlightThatBeginsLeavesTheSpeakerToo() {
        let c = cockpit(seed: 20)
        c.run(10)
        c.engineListenerConditions = SimCockpit.cruise
        XCTAssertTrue(c.listener.makeRoom())
        XCTAssertTrue(c.listener.flight.isWatching)
        XCTAssertFalse(c.mic.isRunning)
        c.run(EngineFlightMonitor.signalLasts - 1)
        XCTAssertFalse(c.mic.isRunning, "not before the sound is over")
        c.run(20) { c.mic.isRunning }
        XCTAssertTrue(c.mic.isRunning)
    }

    // MARK: a cylinder stops

    /// Each sound for the pilot, and whether the microphone and its session were out of the way.
    private struct Told { var moment: EngineMoment, isMicrophoneOpen: Bool, isSessionActive: Bool }

    func testAStoppedCylinderReachesThePilot() throws {
        let log = EngineFlightLog(directory: folder.appendingPathComponent("recordings", isDirectory: true)), c = cockpit(seed: 21, log: log)
        var told: [Told] = []
        c.listener.signal = { m, _ in told.append(Told(moment: m, isMicrophoneOpen: c.mic.isRunning, isSessionActive: c.mic.sessionIsActive)) }
        c.engineListenerConditions = SimCockpit.cruise
        c.run(12 * 60)
        XCTAssertEqual(c.listener.flight.current?.moments ?? [], [], "a healthy engine")
        XCTAssertEqual(c.listener.flight.stage, .comparing)
        c.engine.deadCylinder = 2
        c.engine.rpmTarget *= 0.92
        let seconds = c.run(5 * 60) { !told.isEmpty }
        XCTAssertLessThan(seconds, 180, "\(c.listener.flight.current?.moments ?? [])")
        let first = try XCTUnwrap(told.first)
        XCTAssertFalse(first.isMicrophoneOpen)
        XCTAssertFalse(first.isSessionActive)
        XCTAssertEqual(c.listener.flight.banner, .notice(first.moment))
        XCTAssertTrue(first.moment.isSure)
        c.run(3 * 60)
        XCTAssertEqual(told.count, 1, "one notice, one sound")

        c.engineListenerConditions = SimCockpit.parked
        c.run(70)
        let report = try XCTUnwrap(EngineFlightStore(directory: folder).load().first)
        XCTAssertEqual(report.moments.first?.kind, first.moment.kind)
        guard case .landed = c.listener.flight.banner else { return XCTFail("\(String(describing: c.listener.flight.banner))") }

        // The log gives the same looks to the same rules.
        let recording = try XCTUnwrap(EngineRecording.all(in: log.directory).first)
        XCTAssertEqual(recording.header.kind, .flight)
        let (header, events) = try XCTUnwrap(EngineRecording.readLog(recording.folder)), again = try XCTUnwrap(EngineReplay.fly(events, header.powerplant))
        XCTAssertEqual(again.looks.count, report.looks)
        XCTAssertEqual(again.before.count, report.moments.count)
        XCTAssertTrue(again.isSame, "in flight \(again.before), at home \(again.after.map { ($0.time, $0.kind, $0.isSure) })")
        XCTAssertGreaterThan(events.filter { $0.event == .air }.count, 100, "the altitudes are in it")
    }

    /// The pilot looks at the sound just then: they see the banner, and a sound would need the microphone off. With VoiceOver nobody sees it.
    func testOnTheSoundScreenTheBannerIsEnough() {
        for isVoiceOverOn in [false, true] { onTheSoundScreen(isVoiceOverOn) }
    }

    private func onTheSoundScreen(_ isVoiceOverOn: Bool) {
        let c = cockpit(seed: 21)
        c.device.isVoiceOverOn = isVoiceOverOn
        var told = 0
        c.listener.signal = { _, _ in told += 1 }
        c.engineListenerConditions = SimCockpit.cruise
        c.run(12 * 60)
        c.listener.beginWatching(c.aircraft)
        c.engine.deadCylinder = 2
        c.engine.rpmTarget *= 0.92
        c.run(5 * 60) { c.listener.flight.banner != nil }
        XCTAssertNotNil(c.listener.flight.banner)
        XCTAssertTrue(c.mic.isRunning)
        c.listener.endWatching()
        c.run(60)
        XCTAssertEqual(told, isVoiceOverOn ? 1 : 0, "nor later, when the screen is closed. VoiceOver is on: \(isVoiceOverOn)")
    }
}
