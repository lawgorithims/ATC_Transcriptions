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
        a.withUnsafeBufferPointer { buf.write($0, clipped: false) }
        a.withUnsafeBufferPointer { buf.write($0, clipped: true) }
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
        let listener = EngineListener(store: tempStore())
        XCTAssertFalse(listener.beginMagCheck(AircraftProfile()))
        var bad = AircraftProfile(); var s = spec(); s.cylinders = 5; bad.powerplant = s
        XCTAssertFalse(listener.beginMagCheck(bad))
    }

    func testStatusWordsAreSpecific() {
        XCTAssertTrue(EngineListener.Status.paused(.lowBattery).pilotText(listening: "").contains("20%"))
        XCTAssertTrue(EngineListener.Status.paused(.hot).pilotText(listening: "").contains("hot"))
        XCTAssertEqual(EngineListener.Status.listening.pilotText(listening: "x"), "x")
    }

    func testMagFindingsAreExplainedWithNumbers() {
        XCTAssertTrue(MagCheckSheet.explain(.dropExceeds(.left, dropRPM: 210)).contains("210"))
        XCTAssertTrue(MagCheckSheet.explain(.noDrop(.right)).contains("P-lead"))
        XCTAssertTrue(MagCheckSheet.explain(.rougherOn(.left, riseDB: 8.2)).contains("+8"))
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
        f.reset()
        XCTAssertEqual(f.rowsFilled, 0)
        XCTAssertFalse(f.hasLock)
    }

    /// A run-up where the right mag leaves one plug unfired: BOTH and LEFT healthy, RIGHT with a
    /// dead cylinder at a 100 RPM drop. The averaged combs must show it, not just the summary.
    func testMagCheckCombShowsTheRougherMag() throws {
        let a = try XCTUnwrap(EngineAnalyzer(spec: o360))
        let f = EngineDisplayFrame()
        var m = MagCheckAssist()
        let plan: [(MagCheckAssist.Position, Double, [Double])] = [
            (.both, 1_800, [1, 0.97, 1.02, 0.99]), (.left, 1_720, [1, 0.97, 1.02, 0.99]),
            (.right, 1_700, [1, 0, 1.02, 0.99])]
        for (pos, rpm, strength) in plan {
            for i in 0..<5 {
                let audio = EngineSynth.synthesize(.init(rpm0: rpm, strength: strength, seed: UInt32(40 + i)))
                let r = render(audio, a, f)
                m.record(r, at: pos, frame: f)
            }
        }
        let comb = try XCTUnwrap(m.comb())
        let both = comb.betweenDB[0], left = comb.betweenDB[1], right = comb.betweenDB[2]
        // A healthy mag 80 RPM down is NOT identical to BOTH: RPM alone moves the half-order lines
        // across cabin resonances (~7 dB here). It must stay under the finding threshold.
        XCTAssertLessThan(abs(left - both), MagCheckAssist.Limits().roughnessRiseDB, "a healthy mag is not flagged")
        XCTAssertGreaterThan(right - both, 10, "the mag with an unfired plug lifts its between-firing lines")
        let s = try XCTUnwrap(m.summary())
        XCTAssertTrue(s.findings.contains { if case .rougherOn(.right, _) = $0 { return true }; return false })
        XCTAssertTrue(MagCheckSheet.isRougher(.right, s))
        XCTAssertFalse(MagCheckSheet.isRougher(.left, s))
        XCTAssertEqual(MagCheckSheet.rise(comb, .both), "reference")
    }

    func testMagCheckCombNeedsEveryPosition() {
        var m = MagCheckAssist()
        let r = EngineWindowResult(rpm: 1_800, confidence: 1, horDB: -30, floorDB: -40, clipped: false)
        for _ in 0..<10 { m.record(r, at: .both) }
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
