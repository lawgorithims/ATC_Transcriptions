import XCTest
@testable import ATCTranscribe

/// The engine listener's capture hand-off, baseline storage and gate behaviour. The microphone
/// itself needs a device; everything around it is tested here.
final class EngineListenerTests: XCTestCase {

    private func spec() -> PowerplantSpec {
        var s = PowerplantSpec()
        s.cylinders = 4; s.propBlades = 2
        return s
    }

    // MARK: capture buffer

    func testCaptureBufferDrainsNewestInOrderAndClearsFlags() {
        let buf = EngineCaptureBuffer(capacity: 4000)
        let a: [Float] = (0..<1500).map(Float.init)
        a.withUnsafeBufferPointer { buf.write($0, clipped: true) }
        a.withUnsafeBufferPointer { buf.write($0, clipped: false) }     // a clean chunk does not hide the one before
        var out = [Float](repeating: -1, count: 4000)
        let r = out.withUnsafeMutableBufferPointer { buf.drain(into: $0) }
        XCTAssertEqual(r.count, 3000)
        XCTAssertTrue(r.clipped)
        XCTAssertFalse(r.overflowed)
        XCTAssertEqual(out[0], 0); XCTAssertEqual(out[1499], 1499); XCTAssertEqual(out[1500], 0); XCTAssertEqual(out[2999], 1499)
        let again = out.withUnsafeMutableBufferPointer { buf.drain(into: $0) }
        XCTAssertEqual(again.count, 0, "a drain consumes what it returned")
        XCTAssertFalse(again.clipped, "the clipped flag clears on drain")
    }

    func testCaptureBufferReportsOverflowInsteadOfGrowing() {
        let buf = EngineCaptureBuffer(capacity: 2000)
        let a = [Float](repeating: 1, count: 1500)
        for _ in 0..<3 { a.withUnsafeBufferPointer { buf.write($0, clipped: false) } }
        var out = [Float](repeating: 0, count: 4000)
        let r = out.withUnsafeMutableBufferPointer { buf.drain(into: $0) }
        XCTAssertEqual(r.count, 2000, "never more than capacity")
        XCTAssertTrue(r.overflowed)
    }

    func testCaptureBufferDrainIntoSmallerDestinationReportsLoss() {
        let buf = EngineCaptureBuffer(capacity: 4000)
        let a: [Float] = (0..<3000).map(Float.init)
        a.withUnsafeBufferPointer { buf.write($0, clipped: false) }
        var out = [Float](repeating: 0, count: 2000)
        let r = out.withUnsafeMutableBufferPointer { buf.drain(into: $0) }
        XCTAssertEqual(r.count, 2000)
        XCTAssertTrue(r.overflowed, "samples that did not fit are lost and must be reported")
        XCTAssertEqual(out[1999], 2999, "the newest are kept")
    }

    // MARK: baseline store

    private func tempStore() -> PowerplantBaselineStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EngineBaselines-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return PowerplantBaselineStore(directory: dir)
    }

    private func learnedBaseline() -> PowerplantBaseline {
        var b = PowerplantBaseline()
        for i in 0..<40 {
            b.learn(EngineWindowResult(rpm: 2400, confidence: 1, horDB: -30 + Double(i % 3), floorDB: -40, clipped: false))
        }
        return b
    }

    func testBaselineStoreRoundTrips() {
        let store = tempStore()
        let id = UUID()
        let b = learnedBaseline()
        XCTAssertTrue(store.save(b, aircraft: id, spec: spec()))
        XCTAssertEqual(store.load(aircraft: id, spec: spec()), b)
        XCTAssertEqual(store.load(aircraft: UUID(), spec: spec()), PowerplantBaseline(), "another aircraft has none")
    }

    func testBaselineIsDiscardedWhenThePowerplantChanges() {
        let store = tempStore()
        let id = UUID()
        XCTAssertTrue(store.save(learnedBaseline(), aircraft: id, spec: spec()))
        var threeBlade = spec(); threeBlade.propBlades = 3
        XCTAssertEqual(store.load(aircraft: id, spec: threeBlade), PowerplantBaseline(),
                       "a baseline measured on other orders must not score this engine")
    }

    func testBaselineStoreRemoveAndCorruptFile() throws {
        let store = tempStore()
        let id = UUID()
        XCTAssertTrue(store.save(learnedBaseline(), aircraft: id, spec: spec()))
        store.remove(aircraft: id)
        XCTAssertEqual(store.load(aircraft: id, spec: spec()), PowerplantBaseline())
        try Data("not json".utf8).write(to: store.directory.appendingPathComponent(id.uuidString + ".json"))
        XCTAssertEqual(store.load(aircraft: id, spec: spec()), PowerplantBaseline(), "corrupt loads as empty")
    }

    func testBaselineStoreRefusesAnInvalidSpec() {
        var bad = spec(); bad.cylinders = 5
        XCTAssertFalse(tempStore().save(learnedBaseline(), aircraft: UUID(), spec: bad))
    }

    // MARK: listener gate

    @MainActor
    func testListenerStaysOffWithoutTheGate() throws {
        try XCTSkipIf(Features.engineListener, "only meaningful in a build without the engine-listener gate")
        let listener = EngineListener(store: tempStore())
        var a = AircraftProfile(); a.powerplant = spec()
        XCTAssertFalse(listener.beginMagCheck(a), "no microphone path may open without the gate")
        listener.inFlightEnabled = listener.inFlightEnabled   // triggers a tick
        XCTAssertEqual(listener.status, .off)
    }

    @MainActor
    func testMagCheckRefusesAnAircraftWithoutEngineDetails() {
        let mic = SimMicrophone(), listener = EngineListener(store: tempStore(), mic: mic, isBuiltIn: true)
        defer { listener.shutdown() }
        XCTAssertFalse(listener.beginMagCheck(AircraftProfile()))
        var a = AircraftProfile(); var s = spec(); s.cylinders = 5; a.powerplant = s
        XCTAssertFalse(listener.beginMagCheck(a), "no such engine")
        XCTAssertEqual(mic.starts + mic.asked, 0)
        a.powerplant = spec()
        XCTAssertTrue(listener.beginMagCheck(a), "with them it opens, so the listener is not just off")
    }

    func testStatusWordsAreSpecific() {
        XCTAssertTrue(EngineListener.Status.paused(.lowBattery).pilotText(listening: "").contains("20%"))
        XCTAssertTrue(EngineListener.Status.paused(.hot).pilotText(listening: "").contains("hot"))
        XCTAssertEqual(EngineListener.Status.listening.pilotText(listening: "x"), "x")
    }

    // MARK: the words of the mag check

    private func summary(left: Double = 1_700, right: Double = 1_690, last: MagCheckAssist.Position = .right,
                         closing: MagCheckAssist.Closing = .back, engine: PowerplantSpec = PowerplantSpec(),
                         _ findings: [MagCheckAssist.Finding] = []) -> MagCheckAssist.Summary {
        .init(left: .init(both: 1_800, rpm: left), right: .init(both: 1_800, rpm: right), last: last, closing: closing,
              limits: .of(engine), findings: findings, engine: engine)
    }

    func testMagFindingsAreExplainedWithNumbers() {
        let s = summary()
        XCTAssertEqual(MagCheckWords.explain(.dropExceeds(.left, dropRPM: 210), s), "Left mag drop is 210 RPM, over 175.")
        XCTAssertEqual(MagCheckWords.explain(.differenceExceeds(differenceRPM: 60), s), "The two mags differ by 60 RPM, over 50.")
        XCTAssertTrue(MagCheckWords.explain(.noDrop(.right), s).contains("P-lead"))
        XCTAssertTrue(MagCheckWords.explain(.noDrop(.right), s).contains("less than 20 RPM"))
        XCTAssertTrue(MagCheckWords.explain(.rougherOn(.left, riseDB: 8.2), s).contains("8.2 dB above BOTH and the other mag"))
        XCTAssertTrue(MagCheckWords.explain(.bothRougher(riseDB: 8.2), s).contains("8.2 dB or more above it"))
        XCTAssertTrue(MagCheckWords.explain(.bothRougher(riseDB: 8.2), s).contains("a fouled plug on each mag"))
        for f in [MagCheckAssist.Finding.bothRougher(riseDB: 8.2), .rougherOn(.right, riseDB: 8.2)] {
            XCTAssertTrue(MagCheckWords.explain(f, s).hasSuffix("put it down and run the check again."), "a device in the hand can look the same")
        }
    }

    /// The switch on LEFT turns the RIGHT mag off, so no drop there means the RIGHT one is still firing. The
    /// first version blamed the other one, and a mechanic would have checked the wrong P-lead.
    func testNoDropBlamesTheMagThatShouldBeOff() {
        for (position, live, notLive) in [(MagCheckAssist.Position.left, "RIGHT", "LEFT"), (.right, "LEFT", "RIGHT")] {
            let text = MagCheckWords.explain(.noDrop(position), summary())
            XCTAssertTrue(text.contains("No drop with the switch on \(notLive)"), text)
            XCTAssertTrue(text.contains("the \(live) mag may be staying live"), text)
            XCTAssertFalse(text.contains("the \(notLive) mag may be staying live"), text)
        }
    }

    /// Many POHs allow less than the app checks for, so "within limits" has to say which limits.
    func testMagVerdictNamesItsLimits() {
        let good = summary()
        XCTAssertEqual(MagCheckWords.verdict(good), "Within 175 RPM drop and 50 RPM difference")
        // A build that records is a test: its limits are not proven on real engines, so nothing in it is green.
        XCTAssertEqual(MagCheckWords.tone(good, isTest: false), .good)
        XCTAssertEqual(MagCheckWords.tone(good, isTest: true), .open)
        XCTAssertEqual(MagCheckWords.symbol(good), Features.engineRecorder ? "info.circle" : "checkmark.circle")
        XCTAssertTrue(MagCheckWords.limitsNote(good)?.contains("Your POH may allow less") ?? false)
        let bad = summary(left: 1_799, [.noDrop(.left)])
        XCTAssertEqual(MagCheckWords.verdict(bad), "Find out why before you fly")
        XCTAssertEqual(MagCheckWords.symbol(bad), "exclamationmark.triangle")
        XCTAssertNil(MagCheckWords.limitsNote(bad))
        XCTAssertTrue(MagCheckWords.isDropOut(.left, bad))
        XCTAssertFalse(MagCheckWords.isDropOut(.right, bad))
    }

    /// Drops within the limits are not green when no BOTH after the last mag shows that the throttle stayed put.
    func testAVerdictThatNothingConfirmsSaysSo() {
        let open = summary(last: .left, closing: .notHeard)
        XCTAssertFalse(open.isClean)
        XCTAssertEqual(MagCheckWords.verdict(open), "Within 175 RPM drop and 50 RPM difference, if the throttle did not move")
        XCTAssertEqual(MagCheckWords.symbol(open), "info.circle")
        XCTAssertNotNil(MagCheckWords.limitsNote(open))
        let note = MagCheckWords.closingNote(open, 1) ?? ""
        XCTAssertTrue(note.contains("BOTH was not read after LEFT") && note.contains("the drop on LEFT counts"), note)
        // The engine may have stopped, and then BOTH would only make the prop live.
        XCTAssertEqual(MagCheckWords.switchLine(open, isTwin: false), "If the engine is running, make sure that the switch is on BOTH. If it has stopped on "
                       + "the ground, turn the switch to OFF. To check again, tap Start over.")
        XCTAssertEqual(MagCheckWords.switchLine(summary(), isTwin: true), "Make sure that the switch is on BOTH. To check the other engine, tap Start over.")

        let wrong = summary(closing: .differs(1_700))
        XCTAssertFalse(wrong.isClean)
        XCTAssertEqual(MagCheckWords.verdict(wrong), "Check RIGHT again")
        XCTAssertEqual(MagCheckWords.symbol(wrong), "exclamationmark.triangle")
        XCTAssertNil(MagCheckWords.limitsNote(wrong))
        XCTAssertEqual(MagCheckWords.switchLine(wrong, isTwin: false), "Look at the switch: is it on BOTH?")
        XCTAssertTrue(MagCheckWords.closingNote(wrong, 1)?.contains("BOTH was 1800 RPM before RIGHT and 1700 RPM after it, so the drop on RIGHT does not count") ?? false)
        XCTAssertTrue(MagCheckWords.closingNote(wrong, 0.5)?.contains("850 at the prop") ?? false)

        XCTAssertEqual(MagCheckWords.verdict(summary(left: 1_799, closing: .notHeard, [.noDrop(.left)])), "Find out why before you fly")
        XCTAssertNil(MagCheckWords.closingNote(summary(), 1))
    }

    /// No green check mark for drops that nobody compared with anything.
    func testAGearedEngineIsSentToThePOH() {
        let geared = PowerplantSpec(gearRatio: 0.5), s = summary(left: 1_520, engine: geared)
        XCTAssertEqual(MagCheckWords.verdict(s), "Compare the drops with your POH")
        XCTAssertEqual(MagCheckWords.symbol(s), "info.circle")
        XCTAssertTrue(MagCheckWords.limitsNote(s)?.contains("Geared engines have limits of their own, so the drops are not judged here") ?? false)
        XCTAssertTrue(MagCheckWords.explain(.noDrop(.left), s).contains("less than 28 RPM counts as none"), "the limit that was used")
        let bad = summary(engine: geared, [.noDrop(.left)])
        XCTAssertEqual(MagCheckWords.verdict(bad), "Find out why before you fly")
        XCTAssertTrue(MagCheckWords.limitsNote(bad)?.contains("not judged here") ?? false)
    }

    /// With one electronic ignition a healthy check shows a large difference, and little or no drop on one side. A mag that stays live looks like
    /// that too, so the screen says both, and asks for the manual.
    func testElectronicIgnitionIsSentToItsManual() {
        let engine = PowerplantSpec(ignition: .oneElectronic), s = summary(left: 1_690, right: 1_790, engine: engine)
        XCTAssertEqual(MagCheckWords.verdict(s), "Compare the drops with your POH")
        XCTAssertEqual(MagCheckWords.tone(s, isTest: false), .open)
        XCTAssertTrue(MagCheckWords.limitsNote(s)?.contains("or the manual of the ignition") ?? false)
        let note = MagCheckWords.noDropNote(s) ?? ""
        XCTAssertTrue(note.contains("Little or no drop with the switch on RIGHT. With electronic ignition that can be normal"), note)
        XCTAssertTrue(note.contains("an ignition that stays live when it is switched off looks the same"), note)
        XCTAssertTrue(note.contains("treat the prop as live"), note)
        XCTAssertTrue(MagCheckWords.noDropNote(summary(left: 1_795, right: 1_790, engine: engine))?.contains("the switch on LEFT and on RIGHT.") ?? false)
        XCTAssertNil(MagCheckWords.noDropNote(summary(left: 1_690, right: 1_700, engine: engine)))
        XCTAssertNil(MagCheckWords.noDropNote(summary(left: 1_690, right: 1_790, closing: .differs(1_700), engine: engine)), "that drop does not count")
        XCTAssertNil(MagCheckWords.noDropNote(summary(left: 1_795)), "with two mags it is a finding")
        // And while the check runs, that side is simply read.
        var g = MagCheckGuide(position: .right, isRead: true, rpm: [1_800, 1_690, 1_790], engine: engine)
        XCTAssertEqual(g.text, "RIGHT read. Turn the switch back to BOTH, then tap BOTH.")
        XCTAssertFalse(g.needsAttention)
        g.engine.ignition = .magnetos
        XCTAssertTrue(g.text.hasPrefix("No drop on RIGHT."))
    }

    /// 28 to 48 RPM on a Rotax is a drop, and it is less than 20 at the prop. Of the live mags that the check misses in gusts, most look like that.
    func testAVerySmallDropOfAGearedEngineIsPointedOut() {
        let rotax = PowerplantSpec(gearRatio: 0.412)
        for (left, right, on) in [(1_760.0, 1_600.0, "LEFT"), (1_752, 1_772, "LEFT and on RIGHT"), (1_751, 1_600, nil), (1_773, 1_600, nil)] {
            let note = MagCheckWords.noDropNote(summary(left: left, right: right, engine: rotax))
            XCTAssertEqual(note?.contains("Very small drop with the switch on \(on ?? "-"). If it is usually larger on this engine, run the check again"),
                           on == nil ? nil : true, note ?? "\(left)")
        }
        XCTAssertNil(MagCheckWords.noDropNote(summary(left: 1_760, right: 1_600, last: .left, closing: .differs(1_700), engine: rotax)))
        XCTAssertNil(MagCheckWords.noDropNote(summary(left: 1_779, right: 1_600)), "with direct drive it is a drop or none")
    }

    /// Some tachs of geared engines show the prop's RPM. The numbers have to add up there too.
    func testDropsAreShownAsTheTachMayShowThem() {
        let s = summary(left: 1_681, right: 1_719)
        XCTAssertEqual(MagCheckWords.drop(s.left), "1800 to 1681, drop 119 RPM")
        XCTAssertNil(MagCheckWords.propDrop(s.left, 1))
        XCTAssertNil(MagCheckWords.propDifference(s, 1))
        XCTAssertEqual(MagCheckWords.propDrop(s.left, 0.412), "at the prop: 742 to 693, drop 49 RPM")
        XCTAssertEqual(MagCheckWords.propDrop(s.right, 0.412), "at the prop: 742 to 708, drop 34 RPM")
        XCTAssertEqual(MagCheckWords.propDifference(s, 0.412), "at the prop: 15 RPM")
        XCTAssertEqual(MagCheckWords.drop(.init(both: 1_800, rpm: 1_802)), "1800 to 1802, up 2 RPM")
    }

    /// With the wrong blades or gearing on the profile every RPM is wrong, and only the tach shows it.
    func testBothIsComparedWithTheTach() {
        var g = MagCheckGuide(position: .both, isRead: true, rpm: [1_799, nil, nil])
        XCTAssertEqual(g.text, "BOTH read. Turn the switch to LEFT and tap LEFT, or to RIGHT and tap RIGHT.")
        XCTAssertTrue(g.tachNote?.hasPrefix("Compare with your tach. More than 100 RPM apart?") ?? false, "the number is on the button")
        // BOTH at idle can be read at twice its RPM. Then the details are right, and only the throttle is not.
        XCTAssertTrue(g.tachNote?.contains("Set run-up RPM, then tap BOTH again. If it stays apart at run-up RPM, the engine details are wrong") ?? false)
        g.rpm = [2_830, nil, nil]
        g.engine.gearRatio = 0.667
        XCTAssertTrue(g.tachNote?.hasPrefix("Compare with your tach: 2830 RPM at the crankshaft, 1888 at the prop. More than") ?? false,
                      "a geared engine's tach may show either: \(g.tachNote ?? "")")
    }

    /// Another place for the device makes a good mag look rough, except while the switch is on BOTH and BOTH is tapped once more.
    func testTheDeviceIsMovedOnlyWhileTheSwitchIsOnBoth() {
        XCTAssertTrue(MagCheckGuide().canMoveDevice)
        XCTAssertTrue(MagCheckGuide(position: .both).canMoveDevice)
        XCTAssertTrue(MagCheckGuide(position: .both, isRead: true, rpm: [1_800, 1_700, nil]).canMoveDevice)
        XCTAssertFalse(MagCheckGuide(position: .both, wait: .fell, rpm: [1_800, nil, nil]).canMoveDevice, "the switch may be on a mag")
        XCTAssertFalse(MagCheckGuide(position: .both, isRead: true, mayHaveQuit: true, rpm: [1_800, nil, nil]).canMoveDevice)
        for p in [MagCheckAssist.Position.left, .right] {
            for isRead in [true, false] { XCTAssertFalse(MagCheckGuide(position: p, isRead: isRead, rpm: [1_800, 1_700, 1_700]).canMoveDevice) }
        }
        XCTAssertTrue(MagCheckWords.tooLoud.hasSuffix("then tap BOTH."))
    }

    /// The microphone stops with the switch on one mag. Then the switch comes first, and the microphone after it.
    func testTheSwitchComesBeforeTheMicrophone() {
        for restart in [EngineListener.MagRestart.interrupted, .rpmChanged, .notHeard] {
            XCTAssertEqual(MagCheckGuide(restart: restart).whileNotListening("No sound arrives."), "If the engine is running, make sure that the switch is on BOTH. If it "
                           + "has stopped on the ground, turn the switch to OFF. No sound arrives.")
        }
        let far = MagCheckGuide(restart: .fellFar, unfinished: .left).whileNotListening("No sound arrives.")
        XCTAssertTrue(far.hasPrefix("RPM fell very far on LEFT. If the engine quit or nearly quit, stop the check:"), far)
        XCTAssertTrue(far.hasSuffix("If it has stopped on the ground, turn the switch to OFF. No sound arrives."), far)
        XCTAssertEqual(MagCheckGuide().whileNotListening("No sound arrives."), "No sound arrives.", "nothing was turned yet")
    }

    /// The engine quit before a mag was tapped. As long as it stood still, the page sent the switch to the dead mag, and then to BOTH, "set run-up
    /// RPM": with a stopped engine that only makes the prop live.
    func testAnEngineThatQuitBeforeTheTapIsSpokenOf() {
        let both: [Int?] = [1_800, nil, nil], one: [Int?] = [1_800, 1_700, nil]
        for (g, text) in [
            (MagCheckGuide(position: .both, isRead: true, mayHaveQuit: true, rpm: one, now: 1_800),
             "BOTH read. If the engine quit or ran badly on RIGHT, stop the check: that mag is bad, or the switch was on OFF. If not, turn the switch to RIGHT, then "
                + "tap RIGHT."),
            (.init(position: .both, isRead: true, mayHaveQuit: true, rpm: both, now: 1_800),
             "BOTH read. If the engine quit or ran badly on a mag, stop the check: that mag is bad, or the switch was on OFF. If not, turn the switch to LEFT and tap "
                + "LEFT, or to RIGHT and tap RIGHT."),
            (.init(position: .both, wait: .fell, mayHaveQuit: true, rpm: one, now: 1_200),
             "RPM dropped. If the engine quit or ran badly on RIGHT, stop the check: that mag is bad, or the switch was on OFF. If not, turn the switch to RIGHT, then "
                + "tap RIGHT."),
            (.init(position: .both, wait: .fell, mayHaveQuit: true, isUnheard: true, rpm: one),
             "Engine not heard. If it quit or ran badly on RIGHT, stop the check: that mag is bad, or the switch was on OFF. If it has stopped on the ground, turn the "
                + "switch to OFF. If it runs well, turn the switch to RIGHT, then tap RIGHT."),
        ] {
            XCTAssertEqual(g.text, text)
            XCTAssertTrue(g.needsAttention)
            XCTAssertEqual([.left, .right].filter(g.isNext), g.rpm[1] == nil ? [.left, .right] : [.right], "a pilot who turned the switch and heard it run goes on")
        }
        // BOTH is lost meanwhile. RIGHT is named only where it can be no other.
        XCTAssertTrue(MagCheckGuide(restart: .fellFar, unfinished: .both, rpm: [nil, 1_700, nil]).text.hasPrefix("RPM fell very far on RIGHT. If the engine quit or nearly"))
        XCTAssertTrue(MagCheckGuide(restart: .fellFar, unfinished: .both).text.hasPrefix("RPM fell very far on one mag. If the engine quit or nearly quit, stop"))
        XCTAssertTrue(MagCheckGuide(position: .both, isRead: true, unfinished: .both, rpm: both, now: 1_800).text.contains("ran badly on a mag, stop the check"))
    }

    /// The sentence, the button it is about and what the buttons say, for everything that can go wrong.
    func testMagHintSaysWhatComesNext() {
        typealias Row = (guide: MagCheckGuide, says: String, next: [MagCheckAssist.Position], labels: [String])
        let read: [Int?] = [1_800, nil, nil], half: [Int?] = [nil, 1_700, nil]
        let rows: [Row] = [
            (.init(), "tap BOTH", [.both], ["—", "—", "—"]),
            (.init(restart: .interrupted), "interrupted", [.both], ["—", "—", "—"]),
            (.init(restart: .rpmChanged), "RPM changed, so BOTH is needed again. Turn the switch to BOTH", [.both], ["—", "—", "—"]),
            (.init(restart: .notHeard), "The engine was not heard for a while, so BOTH is needed again. If it has stopped on the ground, turn the switch to OFF. If it is "
                + "running, turn the switch to BOTH, set run-up RPM, then tap BOTH.", [.both], ["—", "—", "—"]),
            (.init(restart: .fellFar, unfinished: .right), "RPM fell very far on RIGHT. If the engine quit or nearly quit, stop the check: that mag is bad, or the switch was on OFF",
             [.both], ["—", "—", "—"]),
            (.init(position: .both), "Listening for the engine", [], ["reading…", "—", "—"]),
            (.init(position: .both, isUnheard: true), "Engine not heard", [], ["reading…", "—", "—"]),
            (.init(position: .both, wait: .tooLow, isUnheard: true), "Engine not heard", [], ["reading…", "—", "—"]),
            // Nobody waits on one mag for a reading that does not come, or looks after the microphone there.
            (.init(position: .left, wait: .noDrop, isUnheard: true, rpm: read),
             "LEFT could not be read. If the engine is running, turn the switch back to BOTH, then tap BOTH. If it has stopped on the ground, turn the switch "
                + "to OFF.", [.both], ["✓ 1800", "not read", "—"]),
            (.init(position: .right, isOverdue: true, rpm: [1_800, 1_700, nil], now: 1_690),
             "RIGHT could not be read. Turn the switch back to BOTH, then tap BOTH. If this happens again, go by your tach.", [.both],
             ["✓ 1800", "✓ 1700", "not read"]),
            (.init(position: .right, isUnheard: true, isOverdue: true, rpm: read), "RIGHT could not be read. If the engine is running", [.both],
             ["✓ 1800", "—", "not read"]),
            (.init(position: .left, wait: .fellLate, isOverdue: true, rpm: read), "tap LEFT again", [.left], ["✓ 1800", "tap again", "—"]),
            // A tap still helps, whether the engine is heard or not.
            (.init(position: .left, wait: .leftEarly, isUnheard: true, rpm: read), "tap LEFT again", [.left], ["✓ 1800", "tap again", "—"]),
            (.init(position: .left, wait: .fellLate, isUnheard: true, rpm: read), "tap LEFT again", [.left], ["✓ 1800", "tap again", "—"]),
            (.init(position: .both, wait: .fell, isUnheard: true, rpm: read), "tap LEFT or RIGHT to match it", [.left, .right], ["✓ 1800", "—", "—"]),
            (.init(position: .both, now: 1_810), "Reading BOTH. Leave everything as it is", [], ["reading…", "—", "—"]),
            (.init(position: .both, wait: .tooLow, now: 1_010), "too low for a run-up", [], ["reading…", "—", "—"]),
            (.init(position: .both, wait: .fell, rpm: read), "If you turned the switch, tap LEFT or RIGHT to match it", [.left, .right], ["✓ 1800", "—", "—"]),
            (.init(position: .both, wait: .fell, rpm: [1_800, 1_700, nil]), "If you turned the switch to RIGHT, tap RIGHT now", [.right], ["✓ 1800", "✓ 1700", "—"]),
            (.init(position: .left, rpm: read, now: 1_700), "Reading LEFT", [], ["✓ 1800", "reading…", "—"]),
            (.init(position: .left, wait: .noDrop, rpm: read), "Little or no drop so far. If the switch is on LEFT, wait", [], ["✓ 1800", "reading…", "—"]),
            (.init(position: .left, wait: .crossed, rpm: read), "RIGHT was not finished, so LEFT takes", [], ["✓ 1800", "reading…", "—"]),
            (.init(position: .left, wait: .fellLate, rpm: read), "tap LEFT again", [.left], ["✓ 1800", "tap again", "—"]),
            (.init(position: .right, wait: .leftEarly, rpm: read), "tap RIGHT again", [.right], ["✓ 1800", "—", "tap again"]),
            (.init(position: .right, wait: .leftEarly, rpm: read), "If the engine quit, stop the check: RIGHT does not fire, or the switch was on OFF.", [.right],
             ["✓ 1800", "—", "tap again"]),
            (.init(position: .both, isRead: true, unfinished: .right, rpm: [1_800, 1_700, nil]),
             "BOTH read. If the engine quit or ran badly on RIGHT, stop the check: that mag is bad, or the switch was on OFF. If not, turn the switch "
                + "to RIGHT, then tap RIGHT.",
             [.right], ["✓ 1800", "✓ 1700", "—"]),
            (.init(position: .both, isRead: true, unfinished: .left, rpm: read), "or the switch was on OFF. If not, turn the switch to LEFT and tap LEFT, or", [.left, .right],
             ["✓ 1800", "—", "—"]),
            (.init(position: .right, isRead: true, isUnheard: true, rpm: [1_800, 1_700, 1_690]),
             "RIGHT read. If the engine is running, turn the switch back to BOTH, then tap BOTH. If it has stopped on the ground, turn the switch to OFF.", [.both],
             ["✓ 1800", "✓ 1700", "✓ 1690"]),
            (.init(position: .left, isRead: true, rpm: [1_800, 1_700, nil]), "Turn the switch back to BOTH", [.both], ["✓ 1800", "✓ 1700", "—"]),
            (.init(position: .both, wait: .notBack, rpm: half, lastBoth: 1_800, now: 1_712), "RPM is not back at 1800", [], ["reading…", "✓ 1700", "—"]),
            (.init(position: .both, isRead: true, again: .right, rpm: [1_740, 1_700, nil]), "so RIGHT has to be read again", [.right], ["✓ 1740", "✓ 1700", "—"]),
            (.init(position: .both, isRead: true, rpm: [1_790, 1_700, nil]), "Turn the switch to RIGHT, then tap RIGHT", [.right], ["✓ 1790", "✓ 1700", "—"]),
            (.init(position: .right, isRead: true, rpm: [1_790, 1_700, 1_690]), "Turn the switch back to BOTH", [.both], ["✓ 1790", "✓ 1700", "✓ 1690"]),
        ]
        for r in rows {
            XCTAssertTrue(r.guide.text.contains(r.says), r.guide.text)
            XCTAssertEqual(MagCheckAssist.Position.allCases.filter(r.guide.isNext), r.next, r.guide.text)
            XCTAssertEqual(MagCheckAssist.Position.allCases.map(r.guide.label), r.labels, r.guide.text)
            let isNormal = r.guide.wait == .fell || r.guide.wait == .crossed      // the pilot turned the switch, and did nothing wrong
            XCTAssertEqual(r.guide.needsAttention, (r.guide.wait != nil && !isNormal) || r.guide.restart != nil || r.guide.again != nil
                           || (r.guide.isUnheard && r.guide.wait != .fell) || r.guide.isOverdue || r.guide.unfinished != nil, r.guide.text)
            for word in ["hold", "Hold", "do not talk"] { XCTAssertFalse(r.guide.text.contains(word), r.guide.text) }
            // The check can be opened in the air, and there nobody may read that the ignition goes off.
            XCTAssertEqual(r.guide.text.contains("to OFF"), r.guide.text.contains("stopped on the ground, turn the switch to OFF"), r.guide.text)
        }
    }

    /// A reason comes back once the engine is heard again. And a mag that was read, and then left before it was read once more, is spoken of too.
    func testOldReasonsAreNotSaid() {
        XCTAssertEqual(MagCheckGuide(position: .both, isRead: true, unfinished: .left, rpm: [1_800, 1_700, nil]).text,
                       "BOTH read. If the engine quit or ran badly on LEFT, stop the check: that mag is bad, or the switch was on OFF. If not, turn the switch to RIGHT, "
                       + "then tap RIGHT.")
        var g = MagCheckGuide(position: .both, wait: .tooLow, isUnheard: true, now: 1_010)
        XCTAssertTrue(g.text.contains("too low for a run-up"), g.text)
        g.now = nil
        XCTAssertTrue(g.text.hasPrefix("Engine not heard"), g.text)
        XCTAssertTrue(g.needsAttention)
        // BOTH was read, and nothing is asked that needs the engine right now.
        g = MagCheckGuide(position: .both, isRead: true, isUnheard: true, rpm: [1_800, nil, nil])
        XCTAssertFalse(g.needsAttention)
    }

    /// A number that changes twice a second makes a sentence unreadable. The RPM of BOTH changes too: it is followed.
    func testNoSentenceShowsTheRPMOfNow() {
        XCTAssertEqual(MagCheckGuide(position: .both, isRead: true, rpm: [1_800, nil, nil]).text, MagCheckGuide(position: .both, isRead: true, rpm: [1_801, nil, nil]).text)
        for wait in [nil, .tooLow, .noDrop, .crossed, .fellLate, .leftEarly, .notBack, .fell] as [MagCheckAssist.Wait?] {
            for p in MagCheckAssist.Position.allCases {
                let texts = [1_640, 1_641].map { MagCheckGuide(position: p, wait: wait, rpm: [1_800, nil, nil], lastBoth: 1_800, now: $0).text }
                XCTAssertEqual(texts[0], texts[1])
            }
        }
    }

    /// No drop on both is one story, not two that blame first one mag and then the other.
    func testNoDropOnEitherMagAsksAboutTheSwitchFirst() {
        let s = summary(left: 1_799, right: 1_800, [.noDrop(.left), .noDrop(.right), .differenceExceeds(differenceRPM: 60)])
        let texts = MagCheckWords.explanations(s)
        XCTAssertEqual(texts.count, 2)
        XCTAssertTrue(texts[0].contains("Was the switch turned?"), texts[0])
        XCTAssertEqual(MagCheckWords.explanations(summary(left: 1_799, [.noDrop(.left)])).count, 1)
        XCTAssertEqual(MagCheckWords.explanations(summary()), [])
    }

    /// The log of a recording is read by people and by tools, also when the program has another name.
    func testFindingsAreShortInTheLog() {
        let all: [MagCheckAssist.Finding] = [.dropExceeds(.left, dropRPM: 190), .differenceExceeds(differenceRPM: 61), .noDrop(.right),
                                             .rougherOn(.left, riseDB: 6.04), .bothRougher(riseDB: 7)]
        XCTAssertEqual(all.map(MagCheckWords.brief), ["left drops 190 RPM", "61 RPM apart", "no drop on right", "left rougher by 6.0 dB",
                                                      "each mag rougher by 7.0 dB"])
    }

    /// The build that is there to find out whether the limits are right must not say that all is well.
    func testATestBuildIsNeverGreen() {
        XCTAssertEqual(MagCheckWords.tone(summary(), isTest: false), .good)
        XCTAssertEqual(MagCheckWords.tone(summary(), isTest: true), .open)
        XCTAssertEqual(MagCheckWords.tone(summary(left: 1_799, [.noDrop(.left)]), isTest: true), .bad)
    }

    /// A mag that stays live gets its check mark too. The warning must not turn into "LEFT read" then.
    func testAMagWithoutADropDoesNotLookFine() {
        var g = MagCheckGuide(position: .left, isRead: true, rpm: [1_800, 1_781, nil])
        XCTAssertEqual(g.text, "No drop on LEFT. Turn the switch back to BOTH, then tap BOTH.")
        XCTAssertTrue(g.needsAttention)
        g.rpm[1] = 1_780
        XCTAssertEqual(g.text, "LEFT read. Turn the switch back to BOTH, then tap BOTH.")
        XCTAssertFalse(g.needsAttention)
    }
}

/// The display frame draws the detector's own inputs; these check it draws them correctly.
final class EngineDisplayFrameTests: XCTestCase {
    private let o360 = PowerplantSpec(cylinders: 4, propBlades: 2, rpmMin: 500, rpmMax: 2_900)

    private func render(_ audio: [Float], _ a: EngineAnalyzer, _ f: EngineDisplayFrame,
                        baseline: PowerplantBaseline = PowerplantBaseline()) -> EngineWindowResult {
        let r = audio.withUnsafeBufferPointer { a.analyze($0, previousRPM: .nan, clipped: false) }
        a.render(into: f, result: r, baseline: baseline)
        return r
    }

    private func meanBetweenDB(_ f: EngineDisplayFrame) -> Double {
        var s = 0.0, n = 0
        for i in 0..<EngineDisplayFrame.slots where f.kinds[i] == .between && f.lineDB[i].isFinite { s += f.lineDB[i]; n += 1 }
        return n > 0 ? s / Double(n) : .nan
    }

    func testCombKindsForAFourCylinderTwoBlade() throws {
        let a = try XCTUnwrap(EngineAnalyzer(spec: o360))
        let f = EngineDisplayFrame()
        _ = render(EngineSynth.synthesize(.init(seed: 3)), a, f)
        XCTAssertEqual(f.kinds[3], .firing, "order 2 is the firing order of a 4-cylinder")
        XCTAssertEqual(f.kinds[7], .firing, "order 4")
        XCTAssertEqual(f.kinds[0], .between, "order 0.5")
        XCTAssertEqual(f.kinds[2], .between, "order 1.5")
        XCTAssertTrue(f.hasLock)
        XCTAssertEqual(f.rpm, 2_400, accuracy: 3)
    }

    func testDeadCylinderFillsTheBetweenSlots() throws {
        let a = try XCTUnwrap(EngineAnalyzer(spec: o360))
        let healthy = EngineDisplayFrame(), dead = EngineDisplayFrame()
        _ = render(EngineSynth.synthesize(.init(seed: 5)), a, healthy)
        _ = render(EngineSynth.synthesize(.init(strength: [1, 0, 1.02, 0.99], seed: 5)), a, dead)
        XCTAssertGreaterThan(meanBetweenDB(dead) - meanBetweenDB(healthy), 10,
                             "the picture must show what the detector measured: between-firing lines up")
    }

    func testNormalBandBracketsHealthyAndNotDead() throws {
        let a = try XCTUnwrap(EngineAnalyzer(spec: o360))
        var baseline = PowerplantBaseline()
        let scratch = EngineDisplayFrame()
        for i in 0..<40 {
            let r = render(EngineSynth.synthesize(.init(rpm0: 2_400 + Double(i % 7 - 3), seed: UInt32(100 + i))), a, scratch)
            baseline.learn(r)
        }
        let healthy = EngineDisplayFrame(), dead = EngineDisplayFrame()
        _ = render(EngineSynth.synthesize(.init(seed: 900)), a, healthy, baseline: baseline)
        _ = render(EngineSynth.synthesize(.init(strength: [1, 0, 1.02, 0.99], seed: 900)), a, dead, baseline: baseline)
        XCTAssertTrue(healthy.normalHighDB.isFinite, "a learned baseline draws a band")
        XCTAssertLessThan(abs(healthy.horDeltaDB), 3)
        XCTAssertGreaterThan(dead.horDeltaDB, 10)
        XCTAssertGreaterThan(meanBetweenDB(dead), dead.normalHighDB, "dead-cylinder bars climb out of the box")
        XCTAssertGreaterThan(dead.zHOR, RoughnessMonitor.zAlert)
    }

    func testNoBandWithoutBaseline() throws {
        let a = try XCTUnwrap(EngineAnalyzer(spec: o360))
        let f = EngineDisplayFrame()
        _ = render(EngineSynth.synthesize(.init(seed: 7)), a, f)
        XCTAssertTrue(f.normalHighDB.isNaN)
        XCTAssertTrue(f.horDeltaDB.isNaN)
    }

    func testSpectrumAndWaterfallRing() throws {
        let a = try XCTUnwrap(EngineAnalyzer(spec: o360))
        let f = EngineDisplayFrame()
        let audio = EngineSynth.synthesize(.init(seed: 11))
        for _ in 0..<(EngineDisplayFrame.rows + 5) { _ = render(audio, a, f) }
        XCTAssertEqual(f.rowsFilled, EngineDisplayFrame.rows, "the waterfall is a fixed ring")
        XCTAssertNotNil(f.rowStart(age: EngineDisplayFrame.rows - 1))
        XCTAssertNil(f.rowStart(age: EngineDisplayFrame.rows))
        XCTAssertEqual(f.spectrumDB.max() ?? -99, 0, accuracy: 0.01, "the loudest column sits at the reference")
        XCTAssertTrue(f.spectrumDB.allSatisfy { $0 >= -EngineDisplayFrame.rangeDB && $0 <= 0 })
        // The 80 Hz firing line (2E at 2400 RPM) is a peak in the column that holds it.
        let col = Int((80 - PowerplantDSP.fMin) / (PowerplantDSP.fMax - PowerplantDSP.fMin) * Double(EngineDisplayFrame.columns))
        XCTAssertGreaterThan(f.spectrumDB[col], -20)
        // Newest row first, once the RPM is another.
        let older = f.spectrumDB
        _ = render(EngineSynth.synthesize(.init(rpm0: 1_500, seed: 11)), a, f)
        let newer = f.spectrumDB
        XCTAssertNotEqual(older, newer)
        for (age, spectrum) in [newer, older].enumerated() {
            let row = try XCTUnwrap(f.rowStart(age: age))
            XCTAssertEqual(Array(f.waterfall[row..<row + EngineDisplayFrame.columns]), spectrum, "row \(age)")
        }
        f.reset()
        XCTAssertEqual(f.rowsFilled, 0)
        XCTAssertFalse(f.hasLock)
    }

    private static let healthy = [1, 0.97, 1.02, 0.99]

    /// BOTH, LEFT, BOTH, RIGHT, BOTH, with a share of full strength for each cylinder. `loud` = the one of the
    /// first four that is too loud for the microphone. (The last one is only asked for its RPM.)
    private func runUp(_ both: [Double] = healthy, left: [Double] = healthy, _ bothAgain: [Double] = healthy,
                       right: [Double] = healthy, loud: Int? = nil, engines: Int = 1) throws -> MagCheckAssist {
        let a = try XCTUnwrap(EngineAnalyzer(spec: o360)), f = EngineDisplayFrame()
        var m = MagCheckAssist(PowerplantSpec(engineCount: engines))
        let plan: [(MagCheckAssist.Position, Double, [Double])] = [
            (.both, 1_800, both), (.left, 1_720, left), (.both, 1_800, bothAgain), (.right, 1_690, right), (.both, 1_800, bothAgain)]
        for (step, (pos, rpm, strength)) in plan.enumerated() {
            m.select(pos)
            for i in 0..<5 {
                let audio = EngineSynth.synthesize(.init(rpm0: rpm, strength: strength, seed: UInt32(40 + i)))
                let r = render(audio, a, f)
                m.record(EngineWindowResult(rpm: r.rpm, confidence: r.confidence, horDB: r.horDB, floorDB: r.floorDB, clipped: step == loud),
                         frame: f)
            }
        }
        return m
    }

    /// A run-up where the right mag leaves one plug unfired: BOTH and LEFT healthy, RIGHT with a
    /// dead cylinder at a 110 RPM drop. The averaged combs must show it, not just the summary.
    func testMagCheckCombShowsTheRougherMag() throws {
        let m = try runUp(right: [1, 0, 1.02, 0.99])
        let comb = try XCTUnwrap(m.comb()), s = try XCTUnwrap(m.summary())
        // A healthy mag 80 RPM down is NOT identical to BOTH: RPM alone moves the half-order lines
        // across cabin resonances. It must stay under the finding threshold.
        XCTAssertTrue(comb.riseDB[0].isNaN, "BOTH is what the mags are compared with")
        XCTAssertLessThan(comb.riseDB[1], MagCheckAssist.roughnessRiseDB, "a healthy mag is not flagged")
        XCTAssertGreaterThan(comb.riseDB[2], MagCheckAssist.roughnessRiseDB + 2, "the mag with an unfired plug lifts its between-firing lines")
        XCTAssertTrue(MagCheckWords.isRougher(.right, s), "got \(s.findings)")
        XCTAssertFalse(MagCheckWords.isRougher(.left, s))
        XCTAssertFalse(comb.isBothRougher)
        XCTAssertEqual(MagCheckWords.rise(comb, .both), "reference")
        XCTAssertEqual(MagCheckWords.against(comb), "BOTH and the other mag")
        XCTAssertTrue(MagCheckWords.combNote(comb).contains("5.5 dB or less"))
    }

    /// The tones of a twin's other engine stand between those of the one that is checked, and made 86 of 1,000 healthy ones look fouled. So
    /// only the RPM is judged there. The log keeps the tones.
    func testATwinIsComparedByRPMOnly() throws {
        for right in [[1, 0, 1.02, 0.99], Self.healthy] {
            let m = try runUp(left: right, right: right, engines: 2), s = try XCTUnwrap(m.summary())
            XCTAssertEqual(s.findings, [])
            XCTAssertFalse(MagCheckAssist.comparesSound(s.engine))
            XCTAssertTrue(try XCTUnwrap(m.comb()).isCompared)
        }
    }

    /// A different plug unfired on each mag. Neither mag is rougher than the other.
    func testMagCheckCombShowsTwoRoughMags() throws {
        let m = try runUp(left: [1, 0, 1.02, 0.99], right: [1, 0.97, 0, 0.99])
        let comb = try XCTUnwrap(m.comb()), s = try XCTUnwrap(m.summary())
        XCTAssertTrue(comb.isBothRougher, "got \(s.findings)")
        XCTAssertGreaterThan(min(comb.riseDB[1], comb.riseDB[2]), MagCheckAssist.bothRiseDB, "the numbers under the panels are the ones that count")
        XCTAssertTrue(MagCheckWords.isRougher(.left, s) && MagCheckWords.isRougher(.right, s))
        XCTAssertFalse(MagCheckWords.isRougher(.both, s))
        XCTAssertEqual(MagCheckWords.against(comb), "BOTH")
        XCTAssertTrue(MagCheckWords.combNote(comb).contains("6.5 dB or less"))
    }

    /// The marks on each mag's panel are the BOTH before that mag, and it is judged by them. Here the two differ
    /// a lot: a cylinder stops firing on LEFT, stays out on the second BOTH, and is back on RIGHT.
    func testEachMagIsHeldToItsOwnBoth() throws {
        let out = [1, 0, 1.02, 0.99]
        let quiet = try XCTUnwrap(runUp().comb()), rough = try XCTUnwrap(runUp(out, left: out, out, right: out).comb())
        let m = try runUp(left: out, out), comb = try XCTUnwrap(m.comb()), s = try XCTUnwrap(m.summary())
        var apart = 0.0
        for k in 0..<MagCheckAssist.roughSlots where quiet.lineDB[0][k].isFinite {
            XCTAssertEqual(comb.referenceDB[1][k], quiet.lineDB[0][k], accuracy: 0.01, "LEFT, tone \(k)")
            XCTAssertEqual(comb.referenceDB[2][k], rough.lineDB[0][k], accuracy: 0.01, "RIGHT, tone \(k)")
            apart = max(apart, rough.lineDB[0][k] - quiet.lineDB[0][k])
        }
        XCTAssertGreaterThan(apart, 10, "or it would not matter which BOTH it is")
        XCTAssertTrue(MagCheckWords.isRougher(.left, s), "got \(s.findings)")
        XCTAssertFalse(MagCheckWords.isRougher(.right, s))
        XCTAssertEqual(comb.referenceDB.map(\.count), [EngineDisplayFrame.slots, EngineDisplayFrame.slots, EngineDisplayFrame.slots])
    }

    /// One of the four was too loud, so nothing is said about how the mags sound: the screen says that they were
    /// not compared, and a finding beside that would contradict it.
    func testOneThatWasTooLoudIsNotCompared() throws {
        for loud in 0..<4 {
            let m = try runUp(right: [1, 0, 1.02, 0.99], loud: loud)
            XCTAssertEqual(try XCTUnwrap(m.comb()).isCompared, false, "too loud in step \(loud)")
            XCTAssertEqual(try XCTUnwrap(m.summary()).findings, [], "too loud in step \(loud)")
        }
    }

    /// Tones this weak come and go with the wind. A cylinder that does not fire leaves far stronger ones.
    func testTonesTooWeakToMatterAreNotRoughness() throws {
        let limit = MagCheckAssist.faintDB + MagCheckAssist.roughnessRiseDB
        XCTAssertFalse(try isRightRougher { _ in limit - 8 })
        XCTAssertFalse(try isRightRougher { _ in limit - 0.5 })
        XCTAssertTrue(try isRightRougher { _ in limit + 0.5 })
    }

    /// The screen shows tenths, and says that a healthy mag stays at 5.5 dB or less.
    func testTheVerdictFollowsFromTheNumberShown() throws {
        for (over, shown) in [(-0.03, "+5.5 dB"), (0.03, "+5.5 dB"), (0.07, "+5.6 dB")] {
            let m = try runUp { _ in MagCheckAssist.faintDB + MagCheckAssist.roughnessRiseDB + over }
            XCTAssertEqual(MagCheckWords.rise(try XCTUnwrap(m.comb()), .right), shown)
            XCTAssertEqual(MagCheckWords.isRougher(.right, try XCTUnwrap(m.summary())), shown != "+5.5 dB", "\(over) dB over the limit")
        }
    }

    /// The lower RPM of a mag can put one tone on a cabin resonance. A cylinder that does not fire lifts several.
    func testOneToneAloneIsNotRoughness() throws {
        XCTAssertFalse(try isRightRougher { $0 == 4 ? -15 : -45 })
        XCTAssertFalse(try isRightRougher { $0 == 2 || $0 == 4 ? -15 : -100 })
        XCTAssertTrue(try isRightRougher { $0 == 2 || $0 == 4 || $0 == 6 ? -15 : -45 })
        XCTAssertFalse(try isRightRougher { $0 >= MagCheckAssist.roughSlots ? -5 : -45 }, "the high tones are the wind's")
    }

    private func isRightRougher(_ onRight: (Int) -> Double) throws -> Bool {
        MagCheckWords.isRougher(.right, try XCTUnwrap(runUp(onRight: onRight).summary()))
    }

    /// A run-up whose tones between the firing tones are at -45 dB, except on RIGHT (by slot).
    private func runUp(onRight: (Int) -> Double) throws -> MagCheckAssist {
        let a = try XCTUnwrap(EngineAnalyzer(spec: o360)), f = EngineDisplayFrame()
        var m = MagCheckAssist()
        for (pos, rpm) in [(MagCheckAssist.Position.both, 1_800.0), (.left, 1_720), (.both, 1_800), (.right, 1_690), (.both, 1_800)] {
            m.select(pos)
            let r = draw(a, f, rpm: rpm) { pos == .right ? onRight($0) : -45 }
            for _ in 0..<5 { m.record(r, frame: f) }
        }
        return m
    }

    /// A comb made to order: the firing and prop tones at 0 dB, and the tones between them where `level` says.
    private func draw(_ a: EngineAnalyzer, _ f: EngineDisplayFrame, rpm: Double, _ level: (Int) -> Double) -> EngineWindowResult {
        var power = [Float](repeating: 0, count: PowerplantDSP.specCount)
        for k in 0..<EngineDisplayFrame.slots {
            let order = 0.5 * Double(k + 1), bin = Int((order * rpm / 60 / PowerplantDSP.binHz).rounded())
            guard bin < power.count else { break }
            power[bin] = a.orders.isFiringOrder(order) || a.orders.isPropOrder(order) ? 1 : Float(pow(10, level(k) / 10))
        }
        let r = EngineWindowResult(rpm: rpm, confidence: 1, horDB: -30, floorDB: -40, clipped: false)
        power.withUnsafeBufferPointer { f.update(power: $0, result: r, orders: a.orders, baseline: PowerplantBaseline()) }
        return r
    }

    func testMagCheckCombNeedsEveryPosition() {
        var m = MagCheckAssist()
        let r = EngineWindowResult(rpm: 1_800, confidence: 1, horDB: -30, floorDB: -40, clipped: false)
        m.select(.both)
        for _ in 0..<10 { m.record(r) }
        XCTAssertEqual(m.rpm(.both), 1_800, accuracy: 0.01)
        XCTAssertNil(m.comb())
    }

    func testPersistenceHistoryReadsOldestFirst() {
        var b = PowerplantBaseline()
        for i in 0..<40 {
            b.learn(EngineWindowResult(rpm: 2_400, confidence: 1, horDB: -30 + Double(i % 3), floorDB: -40, clipped: false))
        }
        let m = RoughnessMonitor(baseline: b)
        XCTAssertEqual(m.recentCount, 0)
        XCTAssertNil(m.recentFlag(0))
        let hors: [Double] = [-30, -30, -10, -30, -10, -10, -30]       // 7 windows; history keeps the last 5
        for h in hors { _ = m.update(EngineWindowResult(rpm: 2_400, confidence: 1, horDB: h, floorDB: -40, clipped: false), learn: false) }
        XCTAssertEqual(m.recentCount, RoughnessMonitor.of)
        let flags = (0..<m.recentCount).map { m.recentFlag($0) }
        XCTAssertEqual(flags, [true, false, true, true, false], "oldest first: windows 3 to 7")
    }
}
