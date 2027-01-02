import AVFoundation
import XCTest
@testable import ATCTranscribe

/// Recordings of engine sound: the file, the hand-off from the audio thread, and what a recording says about itself.
final class EngineRecorderTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("EngineRecorder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    // MARK: the sound file

    private func read(_ url: URL) throws -> (rate: Double, samples: [Float]) {
        let f = try AVAudioFile(forReading: url)
        XCTAssertEqual(f.fileFormat.channelCount, 1)
        XCTAssertEqual(f.fileFormat.streamDescription.pointee.mBitsPerChannel, 16)
        guard f.length > 0 else { return (f.fileFormat.sampleRate, []) }
        let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)))
        try f.read(into: b)
        return (f.fileFormat.sampleRate, Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))))
    }

    /// The app can be ended at any moment, so the file must be right after every piece and not only at the end.
    func testTheSoundFileIsWholeAfterEveryPiece() throws {
        let url = folder.appendingPathComponent("sound.wav")
        let w = try XCTUnwrap(WavFile(path: url.path, rate: 48_000))
        XCTAssertEqual(try read(url).samples.count, 0)
        var all: [Int16] = []
        for piece in [[Int16](repeating: 100, count: 24_000), [Int16.min, -1, 0, 1, .max], []] {
            XCTAssertTrue(piece.withUnsafeBufferPointer { w.append($0) })
            all += piece
            let (rate, samples) = try read(url)     // still open
            XCTAssertEqual(rate, 48_000)
            XCTAssertEqual(samples.map { Int(($0 * 32_768).rounded()) }, all.map(Int.init))
        }
        XCTAssertEqual(w.count, all.count)
        w.close()
        XCTAssertFalse([1].withUnsafeBufferPointer { w.append($0) }, "closed")
        XCTAssertEqual(try Data(contentsOf: url).count, WavFile.headerBytes + 2 * all.count)
    }

    func testTheSoundFileNeverReplacesAnotherOne() throws {
        let url = folder.appendingPathComponent("sound.wav")
        try Data([1, 2, 3]).write(to: url)
        XCTAssertNil(WavFile(path: url.path, rate: 48_000))
        XCTAssertEqual(try Data(contentsOf: url), Data([1, 2, 3]))
        XCTAssertNil(WavFile(path: folder.appendingPathComponent("no/such/folder.wav").path, rate: 48_000))
    }

    // MARK: from the audio thread

    private func take(_ b: EngineRawBuffer, _ most: Int = 100) -> (samples: [Int16], lost: Int, gap: Int, isHole: Bool) {
        var dst = [Int16](repeating: 0, count: most)
        let r = dst.withUnsafeMutableBufferPointer { b.take(into: $0) }
        return (Array(dst[0..<r.count]), r.lost, r.gap, r.isHole)
    }

    func testRawSoundComesOutInOrderAndSaysWhatWasLost() {
        let b = EngineRawBuffer(capacity: 8)
        func write(_ v: ClosedRange<Int>) { v.map { Float($0) / 32_768 }.withUnsafeBufferPointer { b.write($0) } }
        XCTAssertTrue(take(b).samples.isEmpty)
        write(1...5)
        XCTAssertEqual(take(b, 3).samples, [1, 2, 3])
        write(6...9)
        XCTAssertEqual(take(b).samples, [4, 5, 6, 7, 8, 9], "around the end of the ring")
        write(1...8)
        XCTAssertEqual(take(b).lost, 0)
        write(1...11)
        let r = take(b, 4)
        XCTAssertEqual(r.samples, [4, 5, 6, 7], "the newest eight are left")
        XCTAssertEqual(r.lost, 3)
        XCTAssertEqual(take(b).lost, 0, "said once")
        XCTAssertEqual(b.blocks, 4...11)
        write(1...3)
        b.skip(7, isHole: true)
        b.reset()
        XCTAssertNil(b.blocks)
        let empty = take(b)
        XCTAssertTrue(empty.samples.isEmpty)
        XCTAssertEqual(empty.gap, 0)
        XCTAssertFalse(empty.isHole)
        write(1...3)
        b.skip(7, isHole: false)
        b.skip(2, isHole: false)
        var missing = take(b)
        XCTAssertEqual(missing.gap, 9)
        XCTAssertFalse(missing.isHole, "two short ones are no hole")
        b.skip(20, isHole: true)
        b.skip(2, isHole: false)
        missing = take(b)
        XCTAssertEqual(missing.gap, 22)
        XCTAssertTrue(missing.isHole)
        missing = take(b)
        XCTAssertEqual(missing.gap, 0, "said once")
        XCTAssertFalse(missing.isHole)
    }

    func testRawSoundIsRoundedAndNeverOverflows() {
        let b = EngineRawBuffer(capacity: 8)
        [0, 0.6 / 32_768, -0.6 / 32_768, 1, -1, 1.5, -.infinity, .nan].withUnsafeBufferPointer { b.write($0) }
        XCTAssertEqual(take(b).samples, [0, 1, -1, 32_767, -32_768, 32_767, -32_768, 32_767])
    }

    /// The recording holds the same channel as the analysis gets, or it would prove nothing.
    func testTheRecordingAndTheAnalysisGetTheSameChannel() throws {
        for channels in [1, 2, 4] as [AVAudioChannelCount] {
            let format = try XCTUnwrap(SimHardware.format(channels: channels))
            let sink = EngineCaptureBuffer(), raw = EngineRawBuffer()
            let intake = try XCTUnwrap(EngineIntake(from: format, to: sink, keeping: raw))
            let block = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
            block.frameLength = 4_800
            for n in 0..<20 {           // 2 s: 100 Hz on the first channel, 300 Hz on the second
                for i in 0..<4_800 {
                    let t = Double(n * 4_800 + i) / 48_000
                    block.floatChannelData![0][i] = Float(0.5 * sin(2 * .pi * 100 * t))
                    for c in 1..<max(2, Int(channels)) where channels > 1 { block.floatChannelData![c][i] = Float(0.5 * sin(2 * .pi * 300 * t)) }
                }
                intake.take(block)
            }
            var heard = [Float](repeating: 0, count: 16_000)
            let n = heard.withUnsafeMutableBufferPointer { sink.drain(into: $0) }
            XCTAssertEqual(Double(n.count), 8_000, accuracy: 200, "the filter holds back a few hundredths of a second")
            XCTAssertFalse(n.clipped)
            func level(_ hz: Double, _ x: [Float], _ rate: Double) -> Double {
                var re = 0.0, im = 0.0
                for (i, v) in x.enumerated() { re += Double(v) * cos(2 * .pi * hz * Double(i) / rate); im += Double(v) * sin(2 * .pi * hz * Double(i) / rate) }
                return 2 * (re * re + im * im).squareRoot() / Double(x.count)
            }
            let analyzed = Array(heard[2_000..<6_000]), recorded = take(raw, 96_000).samples
            XCTAssertEqual(level(100, analyzed, 4_000), 0.5, accuracy: 0.01, "\(channels) channels")
            XCTAssertLessThan(level(300, analyzed, 4_000), 0.001, "\(channels) channels")
            XCTAssertEqual(recorded.count, 96_000)
            XCTAssertEqual(level(100, recorded.map { Float($0) / 32_768 }, 48_000), 0.5, accuracy: 0.001)
            block.floatChannelData![0][7] = -1
            intake.take(block)
            XCTAssertTrue(heard.withUnsafeMutableBufferPointer { sink.drain(into: $0) }.clipped)
        }
    }

    /// A microphone always hisses. One that brings zeros is muted, or another app has it.
    func testSoundThatIsAllZeroIsNotCalledSound() {
        let b = EngineCaptureBuffer()
        var out = [Float](repeating: 0, count: 100)
        func write(_ v: [Float]) { v.withUnsafeBufferPointer { b.write($0, clipped: false) } }
        func drain() -> (count: Int, silent: Bool) { let r = out.withUnsafeMutableBufferPointer { b.drain(into: $0) }; return (r.count, r.silent) }
        XCTAssertTrue(drain() == (0, true), "nothing came")
        write([0, 0, 0])
        XCTAssertTrue(drain() == (3, true))
        write([0, 0, 1e-6]); write([0, 0])
        XCTAssertTrue(drain() == (5, false))
        write([0])
        XCTAssertTrue(drain() == (1, true), "the sound before was another tick's")
        write([1])
        b.reset()
        XCTAssertTrue(drain() == (0, true))
        XCTAssertEqual(b.passed, 10, "taken or dropped, all of it")
    }

    // MARK: a recording

    /// An airplane with an iPad that records. `blocks`: the sound comes at 48 kHz in blocks of this size, as
    /// on a device, and not at the 4 kHz of the simulated engine.
    @MainActor
    private func cockpit(_ recorder: EngineRecorder, seed: UInt64 = 1, blocks: Int? = nil) -> SimCockpit {
        let c = SimCockpit(SimEngine(SimEngine.o360, seed: seed, rpm: 1_000), recorder: recorder)
        if let blocks { c.mic.hardware = SimHardware(to: c.mic.buffer, keeping: recorder.raw, blocks: blocks) }
        addTeardownBlock { @MainActor in c.listener.shutdown() }
        return c
    }

    @MainActor
    private func recorder(_ maxSeconds: Int = 3_600, minFreeBytes: Int = 1, always: Bool = true) -> EngineRecorder {
        EngineRecorder(directory: folder.appendingPathComponent("recordings", isDirectory: true), maxSeconds: maxSeconds, minFreeBytes: minFreeBytes,
                       always: always)
    }

    /// BOTH, LEFT, BOTH, RIGHT, BOTH, each until it is read.
    @MainActor
    private func runUp(_ c: SimCockpit, left: Double = 100, right: Double = 75) {
        c.engine.power = 0.35
        c.engine.rpmTarget = 1_800
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(4)
        goOn(c, [(.both, 0.0), (.left, left), (.both, 0), (.right, right), (.both, 0)])
        XCTAssertNotNil(c.listener.magSummary)
        c.run(1)
    }

    @MainActor
    private func goOn(_ c: SimCockpit, _ steps: [(MagCheckAssist.Position, Double)]) {
        for (p, drop) in steps {
            c.engine.rpmTarget = 1_800 - drop
            c.run(0.7)
            c.listener.selectMag(p)
            c.run(30) { c.listener.magHeld || c.listener.magSummary != nil }
            c.run(0.4)
        }
    }

    /// The only recording there is, played again: every window and the result as in the app.
    @MainActor
    private func assertPlaysTheSame(_ rec: EngineRecorder, _ c: SimCockpit, file: StaticString = #filePath, line: UInt = #line) throws -> [EngineRecording.Event] {
        let r = try XCTUnwrap(EngineRecording.all(in: rec.directory).first, file: file, line: line)
        let o = try EngineReplay.play(r.folder, scratch: folder.appendingPathComponent("replay", isDirectory: true))
        XCTAssertGreaterThan(o.windows(o.before).count, 20, file: file, line: line)
        XCTAssertEqual(o.windows(o.after).count, o.windows(o.before).count, file: file, line: line)
        XCTAssertEqual(o.same, o.windows(o.before).count, file: file, line: line)
        XCTAssertEqual(o.summary, c.listener.magSummary, file: file, line: line)
        return o.before
    }

    @MainActor
    func testAMagCheckIsRecordedWithWhatThePilotDidAndSaw() throws {
        let rec = recorder(), c = cockpit(rec)
        rec.run = "2 mag check"
        runUp(c)
        XCTAssertFalse(rec.isRecording, "the microphone is off again")
        XCTAssertNil(c.listener.recordedSeconds)
        let all = EngineRecording.all(in: rec.directory)
        let r = try XCTUnwrap(all.first), log = try XCTUnwrap(EngineRecording.readLog(r.folder))
        XCTAssertEqual(all.count, 1)
        XCTAssertTrue(r.id.hasSuffix(" N1 mag check") || r.id.hasSuffix("mag check"), r.id)
        XCTAssertEqual(r.header.kind, .magCheck)
        XCTAssertEqual(r.header.powerplant, c.aircraft.powerplant)
        XCTAssertEqual(r.header.rate, 4_000)
        XCTAssertEqual(r.header.microphone, ["port": "simulated"])
        XCTAssertEqual(r.header.about, ["run": "2 mag check", "aircraft": c.aircraft.id.uuidString])
        XCTAssertLessThan(abs(r.header.started.timeIntervalSinceNow), 60)
        XCTAssertEqual(r.seconds, try XCTUnwrap(log.events.last).t, accuracy: 0.001)
        XCTAssertEqual(log.events.filter { $0.event == .tap }.map(\.position), ["both", "left", "both", "right", "both"])
        XCTAssertEqual(log.events.last?.event, .end)
        XCTAssertEqual(log.events.map(\.t), log.events.map(\.t).sorted())
        XCTAssertGreaterThan(log.events.filter { $0.event == .window }.count, 25)
        XCTAssertTrue(log.events.contains { $0.event == .state && $0.position == "left" && $0.isRead == true && $0.readings?[1] != nil })
        XCTAssertEqual(log.events.filter { $0.event == .device }.count, 1, "once a minute")
        let s = try XCTUnwrap(c.listener.magSummary), result = try XCTUnwrap(r.result)
        XCTAssertEqual(result.left, [Int(s.left.both), Int(s.left.rpm)])
        XCTAssertEqual(result.right, [Int(s.right.both), Int(s.right.rpm)])
        XCTAssertEqual(result.both, Int(s.lastReading.both), "the screen asks whether the tach showed about that, and the notes ask it again")
        XCTAssertEqual(result.verdict, MagCheckWords.verdict(s))
        XCTAssertEqual(result.closing, "back")
        XCTAssertEqual(result.findings, [])
        XCTAssertEqual(result.rises?.count, 2)
        for v in result.rises ?? [] { XCTAssertLessThan(abs(try XCTUnwrap(v)), MagCheckAssist.roughnessRiseDB) }
        XCTAssertEqual(result.isBothRougher, false)
        XCTAssertEqual(log.events.last?.why, "the mag check is complete")
        XCTAssertEqual(log.events.last?.blocks, [400, 400])
        XCTAssertEqual(r.quality, log.events.last?.quality)
        XCTAssertEqual(r.quality?.windows, log.events.filter { $0.event == .window }.count)
        XCTAssertGreaterThan(try XCTUnwrap(log.events.first { $0.event == .window }?.fire), -120)
        XCTAssertEqual(try read(r.folder.appendingPathComponent(EngineRecording.soundName)).samples.count, Int(r.seconds * 4_000 + 0.5))
    }

    @MainActor
    func testTheSoundScreenIsRecordedAndTheScreenCanSayHowLong() throws {
        let rec = recorder(), c = cockpit(rec)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        XCTAssertEqual(c.listener.recordedSeconds, 0)
        c.run(75)
        XCTAssertEqual(Double(try XCTUnwrap(c.listener.recordedSeconds)), 74, accuracy: 1.5)
        c.listener.endWatching()
        XCTAssertNil(c.listener.recordedSeconds)
        let r = try XCTUnwrap(EngineRecording.all(in: rec.directory).first), log = try XCTUnwrap(EngineRecording.readLog(r.folder))
        XCTAssertEqual(r.header.kind, .sound)
        XCTAssertNil(r.result)
        XCTAssertEqual(r.seconds, 74.8, accuracy: 0.3)
        XCTAssertEqual(log.events.filter { $0.event == .device }.count, 2)
    }

    /// What the whole thing is for: the same code makes the same of it on a computer. The hardware decides how large the
    /// blocks are, and the last one can end between two ticks.
    @MainActor
    func testARecordingPlayedAgainGivesTheSameReadings() throws {
        for blocks in [4_800, 9_600, 5_120, 1_024] { try playAgain(blocks) }
    }

    @MainActor
    private func playAgain(_ blocks: Int) throws {
        let rec = EngineRecorder(directory: folder.appendingPathComponent("\(blocks)", isDirectory: true), minFreeBytes: 1, always: true)
        let c = cockpit(rec, seed: 4, blocks: blocks)
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(3)
        c.listener.selectMag(.both)
        c.run(3)
        c.listener.resetMagCheck()
        runUp(c, left: 110, right: 60)
        let r = try XCTUnwrap(EngineRecording.all(in: rec.directory).last)
        XCTAssertEqual(r.header.rate, 48_000)
        XCTAssertEqual(try XCTUnwrap(EngineRecording.readLog(r.folder)).events.last?.blocks, [blocks, blocks])
        let o = try EngineReplay.play(r.folder, scratch: folder.appendingPathComponent("replay \(blocks)", isDirectory: true))
        let windows = o.windows(o.before)
        XCTAssertGreaterThan(windows.count, 30)
        XCTAssertEqual(o.windows(o.after).count, windows.count)
        XCTAssertEqual(o.same, windows.count, "\(blocks): \(zip(windows, o.windows(o.after)).filter { !EngineReplay.isSame($0, $1) }.prefix(3))")
        var other = windows[0]
        other.rpm? += 0.3
        XCTAssertFalse(EngineReplay.isSame(windows[0], other), "the tolerance is for the last digit only")
        /// `t` is a place in the sound file, and the replay's has another rate. `taken` is the same.
        func shown(_ log: [EngineRecording.Event]) -> [EngineRecording.Event] {
            log.filter { [.tap, .state, .startOver, .result].contains($0.event) }.map { var e = $0; e.t = 0; return e }
        }
        XCTAssertEqual(shown(o.after), shown(o.before), "and the screen shows the same")
        XCTAssertEqual(o.summary, c.listener.magSummary)
        XCTAssertNotNil(o.summary)
    }

    /// The buttons work before the microphone does: on a hot device, until it is allowed, or while it starts again.
    @MainActor
    func testATapBeforeTheMicrophoneRunsIsInTheRecording() throws {
        for restarts in [false, true] {
            let rec = EngineRecorder(directory: folder.appendingPathComponent("early tap \(restarts)", isDirectory: true), minFreeBytes: 1, always: true)
            let c = cockpit(rec, seed: 4, blocks: 4_800)
            c.engine.power = 0.35
            c.engine.rpmTarget = 1_800
            c.device.inputs.thermal = restarts ? .nominal : .serious
            XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
            c.run(2)
            c.listener.selectMag(.both)
            c.run(2)
            if restarts { c.listener.setForeground(false); c.run(3); c.listener.setForeground(true) }
            c.device.inputs.thermal = .nominal
            c.run(30) { c.listener.magHeld }
            XCTAssertEqual(c.listener.magPosition, .both, "still the one that was tapped")
            goOn(c, [(.left, 100), (.both, 0), (.right, 75), (.both, 0)])
            XCTAssertNotNil(c.listener.magSummary)
            c.run(1)
            let log = try assertPlaysTheSame(rec, c)
            XCTAssertEqual(log.filter { $0.event == .tap }.map(\.position), ["both", "left", "both", "right", "both"])
            XCTAssertEqual(log.first { $0.event == .tap }?.taken, 0)
        }
    }

    /// "See the sound" is open when the result comes: the microphone stays on, and the recording goes on.
    @MainActor
    func testARecordingThatWentOnAfterTheResultPlaysTheSame() throws {
        let rec = recorder(), c = cockpit(rec, seed: 4, blocks: 4_800)
        c.engine.power = 0.35
        c.engine.rpmTarget = 1_800
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(4)
        goOn(c, [(.both, 0), (.left, 100), (.both, 0), (.right, 75)])
        c.engine.rpmTarget = 1_800
        c.run(0.7)
        c.listener.selectMag(.both)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(20)
        XCTAssertNotNil(c.listener.magSummary)
        XCTAssertTrue(rec.isRecording)
        c.listener.endWatching()
        let log = try assertPlaysTheSame(rec, c)
        let result = try XCTUnwrap(log.firstIndex { $0.event == .result })
        XCTAssertGreaterThan(log[result...].filter { $0.event == .window }.count, 20)
    }

    /// One recording of a steady engine stands for many mag checks, also with the engine's details corrected, and tells how much
    /// of a reading is chance.
    @MainActor
    func testASoundRecordingCanBePlayedAsAMagCheck() throws {
        let rec = recorder(), c = cockpit(rec, seed: 4, blocks: 4_800)
        c.engine.power = 0.35
        c.engine.rpmTarget = 1_800
        c.run(5)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(60)
        c.listener.endWatching()
        let r = try XCTUnwrap(EngineRecording.all(in: rec.directory).first)
        let sound = try ReplaySound(r.folder.appendingPathComponent(EngineRecording.soundName))
        XCTAssertEqual(Double(sound.samples.count) / 4_000, r.seconds, accuracy: 0.1)
        XCTAssertFalse(sound.isLoud(0..<sound.samples.count))
        var h = r.header
        h.kind = .magCheck
        let taps: [(at: Double, position: MagCheckAssist.Position)] = [(2, .both), (12, .left), (22, .both), (32, .right), (42, .both)]
        let steps = EngineReplay.steps(taps: taps, in: sound), scratch = folder.appendingPathComponent("replay", isDirectory: true)
        XCTAssertEqual(steps.filter { $0.what == .tick }.count, sound.samples.count / PowerplantDSP.hopLength)
        var read: [[Double?]] = []
        for late in [0, 700, 1_400] {
            let o = EngineReplay.play(sound, h, EngineReplay.late(steps, by: late), scratch: scratch)
            let s = try XCTUnwrap(o.summary, "\(late) samples later")
            XCTAssertEqual(s.left.both, 1_800, accuracy: 15)
            XCTAssertEqual(s.left.rpm, s.left.both, accuracy: 6, "nobody turned a switch")
            XCTAssertLessThan(try XCTUnwrap(o.windows(o.after).last?.taken), 55 * 4_000, "the app stops listening at the result too")
            read.append(o.windows(o.after).map(\.between))
        }
        h.powerplant.cylinders = 6
        let other = EngineReplay.play(sound, h, steps, scratch: scratch)
        read.append(other.windows(other.after).map(\.between))
        XCTAssertEqual(Set(read).count, 4, "other moments and another engine, other readings")
    }

    @MainActor
    func testEachRunOfTheMicrophoneIsARecording() throws {
        let rec = recorder(), c = cockpit(rec)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(10)
        c.mic.die()                 // a call
        c.run(10)
        c.listener.setForeground(false)
        XCTAssertFalse(rec.isRecording)
        c.run(5)
        c.listener.setForeground(true)
        c.run(2)
        XCTAssertTrue(rec.isRecording)
        c.listener.endWatching()
        let all = EngineRecording.all(in: rec.directory)
        XCTAssertEqual(all.count, 2, "the last one had 2 seconds, which is of no use")
        XCTAssertEqual(Set(all.compactMap(end)), ["the microphone stopped by itself", "the app left the screen"])
        XCTAssertNil(problems(rec), "the pilot ended each of them, or it was long enough to keep")
    }

    private func end(_ r: EngineRecording) -> String? { EngineRecording.readLog(r.folder)?.events.last?.why }

    /// The result of a mag check is kept after its screen was closed, but it ended only its own recording.
    @MainActor
    func testARecordingAfterAMagCheckHasItsOwnEnd() throws {
        let rec = recorder(), c = cockpit(rec)
        runUp(c)
        c.listener.endMagCheck()
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(10)
        c.listener.endWatching()
        XCTAssertEqual(EngineRecording.all(in: rec.directory).map(end), ["the screen was closed", "the mag check is complete"], "newest first")
    }

    @MainActor
    private func problems(_ rec: EngineRecorder) -> String? {
        try? String(contentsOf: rec.directory.appendingPathComponent(EngineRecording.problemsName), encoding: .utf8)
    }

    /// "Start over" and the way back from another app belong to the run. The next screen does not.
    @MainActor
    func testARunLastsUntilItsScreenCloses() {
        let rec = recorder(always: false), c = cockpit(rec), run = "2 mag check"
        rec.run = run
        runUp(c)
        XCTAssertNotNil(c.listener.magSummary)
        XCTAssertEqual(rec.run, run, "the microphone is off, but the result is on the screen")
        c.listener.setForeground(false)
        c.run(5)
        c.listener.setForeground(true)
        c.run(5)
        XCTAssertEqual(rec.run, run)
        c.listener.resetMagCheck()
        c.run(6)
        XCTAssertNotNil(c.listener.recordedSeconds)
        c.listener.endMagCheck()
        XCTAssertNil(rec.run)
        XCTAssertEqual(EngineRecording.all(in: rec.directory).map { $0.header.about["run"] }, [run, run])
    }

    /// Everyone in the cabin is in a recording, so there is none that the pilot did not choose: no sound, no log, and no line
    /// about a problem.
    @MainActor
    func testNothingIsWrittenUntilThePilotChoosesIt() throws {
        let rec = recorder(always: false), c = cockpit(rec)
        XCTAssertFalse(rec.isOn)
        runUp(c)
        XCTAssertNil(rec.withResult, "nothing to answer the tach question for")
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(5)
        XCTAssertNil(c.listener.recordedSeconds)
        XCTAssertNil(c.listener.recorderProblem)
        c.mic.refusal = "Microphone access is off."
        c.listener.setForeground(false)
        c.listener.setForeground(true)
        c.run(5)
        c.listener.endWatching()
        c.listener.endMagCheck()
        XCTAssertFalse(FileManager.default.fileExists(atPath: rec.directory.path), "not even the folder")
        c.mic.refusal = nil
        // A test run says on its page that it is recorded, and only it is.
        rec.run = "1 steady engine"
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(6)
        XCTAssertNotNil(c.listener.recordedSeconds)
        c.listener.endWatching()
        XCTAssertNil(rec.run, "only until its last screen closes")
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(6)
        c.listener.endWatching()
        XCTAssertEqual(EngineRecording.all(in: rec.directory).map { $0.header.about["run"] }, ["1 steady engine"])
    }

    /// An update to a build that does not record must not hide the voices of a cabin, and "Delete all" means all.
    @MainActor
    func testTheListNeedsNoRecorder() throws {
        let rec = recorder(), c = cockpit(rec), files = FileManager.default
        var nothing = EngineRecordingList(in: rec.directory)
        XCTAssertFalse(nothing.isAnything)
        XCTAssertTrue(nothing.isEmpty)
        nothing.hasFlights = true
        XCTAssertFalse(nothing.isEmpty, "what is left of flights can be deleted")
        c.device.inputs.lowPowerMode = true
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        var list = EngineRecordingList(in: rec.directory)
        XCTAssertTrue(list.isAnything, "why nothing was recorded")
        XCTAssertTrue(list.all.isEmpty)
        XCTAssertEqual(list.problems.count, 1)
        let who = c.aircraft.callsign.isEmpty ? c.aircraft.type : c.aircraft.callsign
        XCTAssertTrue(EngineRecordingWords.problem(list.problems[0]).hasSuffix(", \(who): the listener paused: Low Power Mode was on"), list.problems[0])
        XCTAssertFalse(EngineRecordingWords.problem(list.problems[0]).contains("T"), "the pilot's time, not the file's")
        XCTAssertEqual(try rec.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        c.device.inputs.lowPowerMode = false
        c.run(8)
        XCTAssertEqual(EngineRecordingList(in: rec.directory, except: rec.folder).all.count, 0, "not the one that is being made")
        c.listener.endWatching()
        list = EngineRecordingList(in: rec.directory)
        XCTAssertEqual(list.all.count, 1)
        // One that cannot be read is in no list, but it can be deleted.
        try files.removeItem(at: rec.directory.appendingPathComponent(EngineRecording.problemsName))
        try Data("?".utf8).write(to: list.all[0].folder.appendingPathComponent(EngineRecording.logName))
        list = EngineRecordingList(in: rec.directory)
        XCTAssertTrue(list.all.isEmpty && list.problems.isEmpty && list.isAnything)
        try files.removeItem(at: rec.directory)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(6)
        c.listener.endWatching()
        XCTAssertEqual(EngineRecordingList(in: rec.directory).all.count, 1, "the recorder makes the folder again")
    }

    /// The log of the flight that is under way is in no list, and "Delete all" leaves it alone: the rest of it would go into a file that is gone.
    @MainActor
    func testWhatIsBeingWrittenStays() throws {
        let rec = recorder(), log = EngineFlightLog(directory: rec.directory), c = cockpit(rec)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(8)
        c.listener.endWatching()
        log.begin(EngineFlightReport(aircraftID: c.aircraft.id, engine: PowerplantSpec(), start: Date()), at: 0)
        let open = try XCTUnwrap(log.folder)
        XCTAssertEqual(EngineRecordingList(in: rec.directory, except: rec.folder, log.folder).all.count, 1, "the recording")
        XCTAssertTrue(EngineRecordingList.deleteAll(in: rec.directory, except: rec.folder, log.folder))
        XCTAssertFalse(EngineRecordingList(in: rec.directory, except: rec.folder, log.folder).isAnything, "nothing is left to delete")
        log.climbed(FlightConditions(altitudeFt: 4_500), at: 60)
        log.end("the flight is over")
        let all = EngineRecordingList(in: rec.directory, except: rec.folder, log.folder).all
        XCTAssertEqual(all.map(\.folder.lastPathComponent), [open.lastPathComponent])
        XCTAssertEqual(try XCTUnwrap(EngineRecording.readLog(open)).1.map(\.event), [.air, .end], "the whole flight is in it")
        XCTAssertTrue(EngineRecordingList.deleteAll(in: rec.directory, except: rec.folder, log.folder))
        XCTAssertFalse(FileManager.default.fileExists(atPath: open.path))
    }

    /// A build without a list of flights has no other place to delete what a test build noted about them, and one with such a list leaves them in it.
    func testDeleteAllTakesTheNotesAboutFlightsWhereNothingElseDoes() throws {
        let rec = folder.appendingPathComponent("recordings"), store = EngineFlightStore(directory: folder.appendingPathComponent("flights"))
        func fill() throws {
            try FileManager.default.createDirectory(at: rec, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: rec.appendingPathComponent(EngineRecording.problemsName))
            XCTAssertTrue(store.save(EngineFlightReport(aircraftID: UUID(), engine: PowerplantSpec(), start: Date())))
        }
        try fill()
        XCTAssertTrue(EngineRecordingList.deleteAll(in: rec, except: nil))
        XCTAssertFalse(EngineRecordingList(in: rec).isAnything)
        XCTAssertFalse(store.isEmpty, "they stand in their own list")
        try fill()
        XCTAssertTrue(EngineRecordingList.deleteAll(in: rec, flights: store, except: nil))
        XCTAssertFalse(EngineRecordingList(in: rec).isAnything)
        XCTAssertTrue(store.isEmpty)
        XCTAssertTrue(EngineRecordingList.deleteAll(in: rec, flights: store, except: nil), "nothing is there")
    }

    /// Nobody is told to share what cannot be shared, and nobody deletes more than they were asked about.
    func testTheListSaysWhatCanBeSharedAndWhatIsDeleted() {
        typealias W = EngineRecordingWords
        var list = EngineRecordingList()
        list.hasFlights = true
        for text in [W.about(list, records: false, listens: false), W.deleteAll(list).question, W.deleteAll(list).text] {
            XCTAssertFalse(text.lowercased().contains("share"), text)
            XCTAssertFalse(text.contains("recording"), text)
        }
        XCTAssertEqual(W.deleteAll(list).question, "Delete the notes about your flights?")
        list.isAnything = true
        list.problems = ["2027-01-01T10:00:00Z N1: no sound"]
        XCTAssertEqual(W.deleteAll(list).question, "Delete this list?")
        XCTAssertTrue(W.deleteAll(list).text.contains("your flights goes too"), W.deleteAll(list).text)
        XCTAssertTrue(W.about(list, records: false, listens: false).contains("your flights"))
        list.hasFlights = false
        XCTAssertFalse(W.deleteAll(list).text.contains("flights"), W.deleteAll(list).text)
        XCTAssertFalse(W.about(list, records: false, listens: false).contains("flights"))
        list.problems = []
        XCTAssertEqual(W.deleteAll(list).question, "Delete what is left?")
        XCTAssertTrue(W.about(list, records: true, listens: true).contains("adds a file for each flight"))
        XCTAssertFalse(W.about(list, records: true, listens: false).contains("for each flight"))
    }

    /// At home, nobody knows any more why a recording is missing.
    @MainActor
    func testARunWithoutARecordingLeavesALine() throws {
        let rec = recorder(), c = cockpit(rec)
        c.mic.refusal = "Microphone access is off."
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(60)
        XCTAssertEqual(problems(rec)?.split(separator: "\n").count, 1, "once, not on every try")
        XCTAssertEqual(problems(rec)?.contains("Microphone access is off."), true)
        c.mic.refusal = nil
        c.mic.diesAfter = 1.5
        c.run(12)
        let lines = try XCTUnwrap(problems(rec)).split(separator: "\n")
        XCTAssertTrue(lines.contains { $0.contains("deleted after") && $0.hasSuffix("the microphone stopped by itself") }, "\(lines)")
        XCTAssertTrue(EngineRecording.all(in: rec.directory).allSatisfy { $0.id == rec.folder?.lastPathComponent }, "only the one that is being made")
        c.mic.diesAfter = .infinity
        c.run(12)
        c.device.inputs.lowPowerMode = true
        c.run(2)
        c.listener.endWatching()
        XCTAssertEqual(problems(rec)?.hasSuffix(": the listener paused: Low Power Mode was on\n"), true, problems(rec) ?? "")
        XCTAssertEqual(EngineRecording.all(in: rec.directory).count, 1)
    }

    /// The result stays on the screen, and "See the sound" from there makes another recording.
    @MainActor
    func testNotesGoToTheRecordingWithTheResult() throws {
        let rec = recorder(), c = cockpit(rec)
        runUp(c)
        let check = try XCTUnwrap(rec.withResult)
        XCTAssertEqual(check, rec.last)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(6)
        c.listener.endWatching()
        c.run(1)
        XCTAssertNotNil(c.listener.magSummary)
        XCTAssertNotEqual(rec.last, check)
        XCTAssertEqual(rec.withResult, check)
        XCTAssertEqual(EngineRecording.all(in: rec.directory).map(\.header.kind), [.sound, .magCheck], "newest first")
        c.listener.resetMagCheck()
        XCTAssertNil(rec.withResult, "the next one has none yet")
    }

    /// A device that locks itself stops the microphone.
    @MainActor
    func testTheScreenStaysOnWhileTheListenerRunsAndTheResultShows() {
        let c = cockpit(recorder())
        XCTAssertFalse(c.device.screenStaysOn)
        XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
        c.run(2)
        XCTAssertTrue(c.device.screenStaysOn)
        c.device.inputs.thermal = .serious
        c.run(1)
        XCTAssertFalse(c.device.screenStaysOn, "nothing listens")
        c.device.inputs.thermal = .nominal
        c.run(6)
        XCTAssertTrue(c.device.screenStaysOn)
        c.listener.endMagCheck()
        XCTAssertFalse(c.device.screenStaysOn)
        runUp(c)
        XCTAssertNotNil(c.listener.magSummary)
        XCTAssertNil(c.listener.recordedSeconds, "the microphone is off")
        XCTAssertTrue(c.device.screenStaysOn, "the pilot reads the result")
        c.listener.setForeground(false)
        XCTAssertFalse(c.device.screenStaysOn)
        c.listener.setForeground(true)
        XCTAssertTrue(c.device.screenStaysOn)
        c.run(ListenerPowerPolicy.runUpSeconds - 10)
        XCTAssertTrue(c.device.screenStaysOn, "coming back to the app was something")
        c.run(20)
        XCTAssertFalse(c.device.screenStaysOn, "nobody reads that long")
        c.listener.endMagCheck()
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(1)
        c.listener.shutdown()
        XCTAssertFalse(c.device.screenStaysOn)
    }

    /// Nobody does anything for that long. Most of it is not played: only the clock counts here.
    @MainActor
    private func wait(_ c: SimCockpit, _ seconds: TimeInterval) {
        c.device.now += seconds - 2
        c.run(2)
    }

    /// A device that nobody touches any more may lock itself, and that closes the microphone. Until then a run-up goes on in Low Power Mode too. Both counted
    /// from when the page was opened: whoever did the second run-up of the day, or came back from a long call, had less, or nothing.
    @MainActor
    func testEverythingThatThePilotDoesStartsTheTimeAgain() {
        let most = ListenerPowerPolicy.runUpSeconds
        func forgotten(_ name: String, _ opens: (SimCockpit) -> Void, then does: (SimCockpit) -> Void) {
            let c = cockpit(recorder(always: false))
            c.engine.power = 0.35
            c.engine.rpmTarget = 1_800
            opens(c)
            wait(c, most - 20)
            does(c)
            wait(c, most - 20)
            XCTAssertTrue(c.device.screenStaysOn, name)
            XCTAssertEqual(c.listener.status, .listening, name)
            c.device.inputs.lowPowerMode = true
            c.run(2)
            XCTAssertEqual(c.listener.status, .listening, "\(name): a run-up goes on")
            c.device.inputs.lowPowerMode = false
            c.run(20)
            XCTAssertFalse(c.device.screenStaysOn, "\(name): nobody is there")
            XCTAssertEqual(c.listener.status, .listening, "\(name): as long as the device stays unlocked")
            c.device.inputs.lowPowerMode = true
            c.run(2)
            XCTAssertEqual(c.listener.status, .paused(.lowPowerMode), "\(name): a forgotten one ends then")
            does(c)
            c.run(2)
            XCTAssertEqual(c.listener.status, .listening, "\(name): and goes on")
            XCTAssertTrue(c.device.screenStaysOn, name)
        }
        func check(_ c: SimCockpit) { XCTAssertTrue(c.listener.beginMagCheck(c.aircraft)) }
        forgotten("a tap", check) { $0.listener.selectMag(.both) }
        forgotten("Start over", check) { $0.listener.resetMagCheck() }
        forgotten("coming back", check) { $0.listener.setForeground(false); $0.listener.setForeground(true) }
        forgotten("the answer about the microphone", check) { $0.listener.retryMicrophone() }
    }

    /// The sound screen can stay open for hours, for the battery test too. The device then goes by its own Auto-Lock.
    @MainActor
    func testTheSoundScreenLetsTheDeviceLockAfterAWhile() {
        let c = cockpit(recorder(always: false))
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        wait(c, ListenerPowerPolicy.runUpSeconds - 10)
        XCTAssertTrue(c.device.screenStaysOn)
        c.run(20)
        XCTAssertFalse(c.device.screenStaysOn)
        XCTAssertEqual(c.listener.status, .listening)
    }

    /// In Low Power Mode, or with little charge, the page said "Not recording" as soon as the result showed, and then the screen went dark.
    @MainActor
    func testAResultStaysReadableOnALowBattery() throws {
        for isLowPower in [true, false] {
            let rec = recorder(), c = cockpit(rec)
            c.device.inputs.lowPowerMode = isLowPower
            if !isLowPower { c.device.inputs.batteryLevel = 0.1; c.device.inputs.charging = false }
            runUp(c)
            c.run(5)
            XCTAssertNotNil(c.listener.magSummary)
            XCTAssertEqual(c.listener.status, .waiting, "nothing is paused: the check is over")
            XCTAssertNil(c.listener.recorderProblem)
            XCTAssertNil(problems(rec))
            XCTAssertTrue(c.device.screenStaysOn, "the pilot reads the result")
            XCTAssertEqual(EngineRecording.all(in: rec.directory).count, isLowPower ? 1 : 2)
        }
    }

    // MARK: is it of use?

    @MainActor
    func testARecordingSaysWhetherItsSoundIsOfUse() throws {
        func record(_ change: (SimCockpit) -> Void) throws -> (live: EngineRecording.Quality.Verdict?, EngineRecording.Quality) {
            let rec = EngineRecorder(directory: folder.appendingPathComponent(UUID().uuidString, isDirectory: true), minFreeBytes: 1, always: true), c = cockpit(rec)
            c.engine.power = 0.35
            c.engine.rpmTarget = 1_800
            c.run(5)
            change(c)
            XCTAssertTrue(c.listener.beginWatching(c.aircraft))
            XCTAssertNil(c.listener.recordedSound, "too early to say")
            c.run(30)
            let live = c.listener.recordedSound
            c.listener.endWatching()
            XCTAssertNil(c.listener.recordedSound)
            return (live, try XCTUnwrap(EngineRecording.all(in: rec.directory).first?.quality))
        }
        let good = try record { _ in }
        XCTAssertEqual(good.live, .good)
        XCTAssertEqual(good.1.verdict, .good)
        XCTAssertGreaterThan(good.1.heard, good.1.windows - 4)
        XCTAssertGreaterThan(good.1.windows, 45)
        XCTAssertEqual(good.1.tooLoud, 0)
        let loud = try record { $0.mic.fullScale = 0.3 }
        XCTAssertEqual(loud.live, .tooLoud)
        XCTAssertEqual(loud.1.verdict, .tooLoud)
        let covered = try record { $0.mic.gain = 0.001 }
        XCTAssertEqual(covered.live, .quiet)
        XCTAssertEqual(covered.1.verdict, .quiet)
        XCTAssertLessThan(covered.1.peakDB, -45)
    }

    /// iOS gives an app that may not listen, or a muted microphone, nothing but zeros: a clock that runs, and no sound.
    @MainActor
    func testAMicrophoneThatBringsZerosIsNoticed() {
        let rec = recorder(), c = cockpit(rec)
        c.mic.gain = 0
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(3)
        XCTAssertEqual(c.listener.recordedSound, .silent)
        c.run(2, until: { c.listener.status != .listening })
        XCTAssertEqual(c.listener.status, .unavailable("No sound is coming from the microphone. Trying again."))
        c.mic.gain = 1
        c.run(12)
        XCTAssertEqual(c.listener.status, .listening)
        XCTAssertNotEqual(c.listener.recordedSound, .silent)
    }

    /// Zeros are no sound: they are no reason to try again every few seconds for as long as the screen is open.
    @MainActor
    func testAMicrophoneThatOnlyBringsZerosIsTriedLessAndLess() {
        for bringsNothing in [false, true] {
            let c = cockpit(recorder())
            c.mic.gain = 0
            c.mic.isDead = bringsNothing
            XCTAssertTrue(c.listener.beginWatching(c.aircraft))
            c.run(600)
            XCTAssertEqual(c.mic.starts, 26, bringsNothing ? "nothing" : "zeros")
            c.listener.endWatching()
        }
    }

    func testTheVerdictOnTheSound() {
        func verdict(_ windows: Int, _ tooLoud: Int, _ peak: Double) -> EngineRecording.Quality.Verdict {
            EngineRecording.Quality(windows: windows, tooLoud: tooLoud, peak: peak).verdict
        }
        XCTAssertEqual(verdict(60, 6, 1), .good, "one in ten is allowed: a radio call, a bump")
        XCTAssertEqual(verdict(60, 7, 1), .tooLoud)
        XCTAssertEqual(verdict(60, 0, 0.0057), .good)
        XCTAssertEqual(verdict(60, 0, 0.0055), .quiet)
        XCTAssertEqual(verdict(60, 0, 0), .silent)
        XCTAssertEqual(verdict(0, 0, 0.5), .good, "too short for a reading")
        XCTAssertEqual(EngineRecording.Quality(peak: 0.5).peakDB, -6.02, accuracy: 0.01)
        XCTAssertEqual(EngineRecording.Quality().peakDB, -.infinity)
    }

    @MainActor
    func testARecordingThatCannotGoOnSaysWhyAndTheListenerGoesOn() throws {
        var rec = recorder(20), c = cockpit(rec)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(40)
        XCTAssertNil(c.listener.recordedSeconds)
        XCTAssertEqual(c.listener.recorderProblem, "The recording ended: an hour is recorded.")
        XCTAssertEqual(c.listener.status, .listening)
        XCTAssertEqual(try XCTUnwrap(EngineRecording.all(in: rec.directory).first).seconds, 20, accuracy: 0.7)
        c.listener.endWatching()

        rec = recorder(minFreeBytes: .max)
        c = cockpit(rec)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(5)
        XCTAssertNil(c.listener.recordedSeconds)
        XCTAssertEqual(c.listener.recorderProblem, "Not recording: less than 0.5 GB is free on this device.")
        XCTAssertEqual(c.listener.status, .listening)
        XCTAssertEqual(EngineRecording.all(in: rec.directory).count, 1, "only the one from before")
    }

    /// The app does not get to run for a while, as when iOS is busy: what is lost is lost, and the log says so.
    @MainActor
    func testLostSoundIsInTheLog() throws {
        let rec = recorder(), c = cockpit(rec, blocks: 4_800)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(5)
        c.isStuck = true
        c.run(12)
        c.isStuck = false
        c.run(5)
        c.listener.endWatching()
        let r = try XCTUnwrap(EngineRecording.all(in: rec.directory).first), log = try XCTUnwrap(EngineRecording.readLog(r.folder))
        let lost = log.events.filter { $0.event == .lost }.compactMap(\.samples).reduce(0, +)
        XCTAssertEqual(Double(lost) / 48_000, 4.3, accuracy: 0.6)
        XCTAssertEqual(r.seconds + Double(lost) / 48_000, 21.8, accuracy: 0.2)
        // What came after it is still heard at the right moments.
        let o = try EngineReplay.play(r.folder, scratch: folder.appendingPathComponent("replay", isDirectory: true))
        XCTAssertEqual(o.windows(o.after).count, o.windows(o.before).count)
        XCTAssertEqual(o.same, o.windows(o.before).count)
        XCTAssertGreaterThan(o.same, 10)
    }

    /// The hardware drops blocks when nobody takes them for about 2 s, and says nothing. The listener never got them either.
    @MainActor
    func testSoundThatTheHardwareDroppedIsInTheLog() throws {
        let rec = recorder(), c = cockpit(rec, blocks: 4_800), hardware = try XCTUnwrap(c.mic.hardware)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(5)
        hardware.isDropping = true
        c.run(0.7)
        hardware.isDropping = false
        c.run(10)
        c.listener.endWatching()
        let r = try XCTUnwrap(EngineRecording.all(in: rec.directory).first), log = try XCTUnwrap(EngineRecording.readLog(r.folder))
        XCTAssertEqual(log.events.filter { $0.event == .gap }.map(\.samples), [7 * 4_800])
        XCTAssertEqual(log.events.filter { $0.event == .gap }.map(\.isHole), [true])
        XCTAssertTrue(log.events.filter { $0.event == .lost }.isEmpty)
        let o = try EngineReplay.play(r.folder, scratch: folder.appendingPathComponent("replay", isDirectory: true))
        XCTAssertEqual(o.same, o.windows(o.before).count, "the replay has the same hole")
        XCTAssertGreaterThan(o.same, 15)
    }

    /// Half a second is missing: nobody knows what the throttle did meanwhile, and the sound before it and after it is not one. A shorter
    /// hole only costs a reading.
    @MainActor
    func testAHoleInTheSoundInterruptsTheCheck() throws {
        for (seconds, restart) in [(0.3, nil), (0.7, .interrupted)] as [(Double, EngineListener.MagRestart?)] {
            let c = cockpit(recorder(always: false), blocks: 4_800), hardware = try XCTUnwrap(c.mic.hardware)
            c.engine.power = 0.35
            c.engine.rpmTarget = 1_800
            XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
            c.run(6)
            c.listener.selectMag(.both)
            c.run(30) { c.listener.magHeld }
            XCTAssertTrue(c.listener.magHeld)
            hardware.isDropping = true
            c.run(seconds)
            hardware.isDropping = false
            c.run(1.5)
            XCTAssertEqual(c.listener.magRestart, restart, "\(seconds) s")
        }
    }

    /// Two short holes in one half second are no long one: the check goes on. The log had only their sum, so in the replay it started over.
    @MainActor
    func testTheReplayHasTheSameHoles() throws {
        for (pieces, isHole) in [([0.3, 0.3], false), ([0.6], true)] {
            let rec = recorder(), c = cockpit(rec, blocks: 4_800), hardware = try XCTUnwrap(c.mic.hardware)
            c.engine.power = 0.35
            c.engine.rpmTarget = 1_800
            XCTAssertTrue(c.listener.beginMagCheck(c.aircraft))
            c.run(6)
            c.listener.selectMag(.both)
            c.run(30) { c.listener.magHeld }
            c.isStuck = true        // all of it comes with the same tick
            for s in pieces {
                hardware.isDropping = true
                c.run(s)
                hardware.isDropping = false
                c.run(0.2)
            }
            c.isStuck = false
            c.run(6)
            XCTAssertEqual(c.listener.magRestart, isHole ? .interrupted : nil)
            c.listener.endMagCheck()
            let r = try XCTUnwrap(EngineRecording.all(in: rec.directory).first), log = try XCTUnwrap(EngineRecording.readLog(r.folder))
            let gaps = log.events.filter { $0.event == .gap }
            XCTAssertEqual(gaps.map(\.isHole), [isHole])
            XCTAssertGreaterThan(gaps.compactMap(\.samples).reduce(0, +), 24_000, "half a second in both")
            let o = try EngineReplay.play(r.folder, scratch: folder.appendingPathComponent("replay", isDirectory: true))
            XCTAssertEqual(o.same, o.windows(o.before).count)
            XCTAssertEqual(o.windows(o.after).count, o.windows(o.before).count)
        }
    }

    // MARK: the list

    /// iOS keeps its own copy of a zip file when the app is ended while it is made, and that has the voices of a cabin too. The name of its folder is nowhere
    /// documented, so this test says when a new iOS has another one.
    func testWhatIOSLeavesOfAZipFileIsDeleted() throws {
        let files = FileManager.default, what = folder.appendingPathComponent("A recording", isDirectory: true)
        try files.createDirectory(at: what, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: what.appendingPathComponent("sound.wav"))
        var failure: NSError?, place: URL?
        NSFileCoordinator().coordinate(readingItemAt: what, options: .forUploading, error: &failure) { place = $0 }
        XCTAssertNil(failure)
        let zip = try XCTUnwrap(place)
        XCTAssertTrue(zip.deletingLastPathComponent().lastPathComponent.hasPrefix(EngineRecording.systemZips), zip.path)
        XCTAssertEqual(zip.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath().path,
                       files.temporaryDirectory.resolvingSymlinksInPath().path)
        let left = files.temporaryDirectory.appendingPathComponent(EngineRecording.systemZips + "test", isDirectory: true)
        let other = files.temporaryDirectory.appendingPathComponent("Not a " + EngineRecording.systemZips, isDirectory: true)
        for f in [left, other] { try files.createDirectory(at: f, withIntermediateDirectories: true) }
        defer { try? files.removeItem(at: other) }
        EngineRecording.deleteZip()
        XCTAssertFalse(files.fileExists(atPath: left.path))
        XCTAssertTrue(files.fileExists(atPath: other.path))
    }

    @MainActor
    func testARecordingThatWasCutShortIsStillThere() throws {
        let rec = recorder(), c = cockpit(rec)
        XCTAssertTrue(c.listener.beginWatching(c.aircraft))
        c.run(10)
        let inUse = try XCTUnwrap(rec.folder)       // the app is ended here
        let copy = rec.directory.appendingPathComponent("copy", isDirectory: true)
        try FileManager.default.copyItem(at: inUse, to: copy)
        let log = copy.appendingPathComponent(EngineRecording.logName)
        try (try Data(contentsOf: log)).dropLast(9).write(to: log)
        let r = try XCTUnwrap(EngineRecording(copy))
        XCTAssertEqual(r.seconds, 9.5, accuracy: 0.8)
        XCTAssertGreaterThan(try read(copy.appendingPathComponent(EngineRecording.soundName)).samples.count, 35_000)
        XCTAssertGreaterThan(try XCTUnwrap(EngineRecording.readLog(copy)).events.count, 8)
    }

    func testNotesAreKeptAndForeignFoldersAreLeftOut() throws {
        func make(_ name: String, _ started: TimeInterval) throws -> URL {
            let f = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            var h = EngineRecording.Header()
            h.started = Date(timeIntervalSince1970: started)
            h.rate = 48_000
            try EngineRecording.encoder().encode(h).write(to: f.appendingPathComponent(EngineRecording.logName))
            return f
        }
        let old = try make("b", 1_000), new = try make("a", 2_000)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("other"), withIntermediateDirectories: true)
        XCTAssertEqual(EngineRecording.all(in: folder).map(\.id), ["a", "b"], "newest first")
        XCTAssertEqual(try XCTUnwrap(EngineRecording(new)).seconds, 0, "no sound file")
        let r = try XCTUnwrap(EngineRecording(old))
        XCTAssertTrue(r.notes.isEmpty)
        let notes = EngineRecording.Notes(tachAgrees: false, tachBoth: 1_350, place: .mount, switchFollowed: .unsure, rough: .left,
                                          text: "on the yoke\n\"loud\"")
        XCTAssertTrue(r.save(notes))
        XCTAssertEqual(EngineRecording(old)?.notes, notes)
        XCTAssertFalse(notes.isEmpty)
        XCTAssertFalse(EngineRecording.Notes(place: .lap).isEmpty)
        XCTAssertEqual(EngineRecording.all(in: folder.appendingPathComponent("nothing")), [])
    }
}

/// The hardware between a simulated engine and the listener: 48 kHz, in blocks of its own size.
final class SimHardware {
    private let buffer: EngineCaptureBuffer, raw: EngineRawBuffer?
    private let up: AVAudioConverter, low: AVAudioPCMBuffer, high: AVAudioPCMBuffer, block: AVAudioPCMBuffer
    private var intake: EngineIntake, waiting: [Float] = [], place: AVAudioFramePosition = 1_000_000
    /// Its sound goes nowhere, but its clock goes on.
    var isDropping = false

    init?(to buffer: EngineCaptureBuffer, keeping raw: EngineRawBuffer?, blocks: Int) {
        guard let from = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: PowerplantDSP.sampleRate, channels: 1, interleaved: false),
              let to = SimHardware.format(channels: 1),
              let intake = EngineIntake(from: to, to: buffer, keeping: raw), let up = AVAudioConverter(from: from, to: to),
              let low = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: 4_000), let high = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: 48_000),
              let block = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(blocks))
        else { return nil }
        self.buffer = buffer; self.raw = raw
        self.intake = intake; self.up = up; self.low = low; self.high = high; self.block = block
        block.frameLength = block.frameCapacity
    }

    /// The microphone starts: as in `EngineMicCapture`, with nothing left over from the time before.
    func open() {
        guard let fresh = EngineIntake(from: block.format, to: buffer, keeping: raw) else { return assertionFailure("it was made once before") }
        intake = fresh
        up.reset()
        waiting.removeAll()
    }

    /// More than two channels need a layout: here they are just numbered, as some audio hardware gives them.
    static func format(channels: AVAudioChannelCount) -> AVAudioFormat? {
        guard channels > 2 else { return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: channels, interleaved: false) }
        return AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)
            .map { AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: $0) }
    }

    func hear(_ samples: [Float]) {
        low.frameLength = AVAudioFrameCount(samples.count)
        for (i, v) in samples.enumerated() { low.floatChannelData![0][i] = v }
        var fed = false
        up.convert(to: high, error: nil) { _, state in
            state.pointee = fed ? .noDataNow : .haveData
            defer { fed = true }
            return fed ? nil : self.low
        }
        waiting += UnsafeBufferPointer(start: high.floatChannelData![0], count: Int(high.frameLength))
        let size = Int(block.frameLength)
        while waiting.count >= size {
            for i in 0..<size { block.floatChannelData![0][i] = waiting[i] }
            waiting.removeFirst(size)
            if !isDropping { intake.take(block, at: AVAudioTime(sampleTime: place, atRate: 48_000)) }
            place += AVAudioFramePosition(size)
        }
    }
}
