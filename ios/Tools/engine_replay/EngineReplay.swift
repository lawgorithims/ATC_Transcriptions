import AVFoundation
import Foundation
#if canImport(ATCTranscribe)
@testable import ATCTranscribe      // in the unit tests; the tool compiles the listener's files itself
#endif

/// Plays a recording from a test build (`EngineRecording`) through the engine listener again.
///
/// The sound takes the same way as in the app, from `EngineIntake` on. The log says when the pilot tapped, and how much
/// sound the listener had by then and on each tick, so the same code makes the same readings of it. Changed code shows
/// what the change does with a real engine. The taps, the engine's details and the ticks can also be made up
/// (`steps`): then one recording of a steady engine stands for many mag checks that nobody has to fly for.
@MainActor
enum EngineReplay {
    enum Problem: Error { case notARecording(URL), noSound(URL), engineOutOfRange([PowerplantSpec.Problem]) }

    /// Something that happens to the listener, and how much sound (4 kHz samples) has come by then.
    struct Step {
        enum What: Equatable { case tick, tap(MagCheckAssist.Position), startOver, hole }
        var at: Int
        var what: What
        /// The microphone was overdriven in the sound of this tick.
        var isLoud = false
    }

    struct Outcome {
        let header: EngineRecording.Header
        /// The log from the app, and the one that the replay made.
        let before: [EngineRecording.Event], after: [EngineRecording.Event]
        /// Of the replay, when it got that far.
        let summary: MagCheckAssist.Summary?
        let comb: MagCheckAssist.Comb?

        func windows(_ log: [EngineRecording.Event]) -> [EngineRecording.Event] { log.filter { $0.event == .window } }
        func result(_ log: [EngineRecording.Event]) -> EngineRecording.Event? { log.last { $0.event == .result } }
        /// Windows that are in both logs and read the same.
        var same: Int { zip(windows(before), windows(after)).filter { EngineReplay.isSame($0, $1) }.count }
    }

    /// The sound file has 16 bits for each sample, and the app had more: the last digit that a log has can be another.
    nonisolated static func isSame(_ a: EngineRecording.Event, _ b: EngineRecording.Event) -> Bool {
        func near(_ x: Double?, _ y: Double?, _ digit: Double) -> Bool {
            guard let x, let y else { return (x == nil) == (y == nil) }
            return abs(x - y) < 1.5 * digit
        }
        return a.event == b.event && a.taken == b.taken && a.clipped == b.clipped && near(a.rpm, b.rpm, 0.1)
            && near(a.confidence, b.confidence, 0.01) && near(a.between, b.between, 0.1) && near(a.floor, b.floor, 0.1) && near(a.fire, b.fire, 0.1)
    }

    /// The log with `taken` as a place in the sound file. Sound that never got into the file moves everything after it.
    static func inTheFile(_ log: [EngineRecording.Event], rate: Int) -> [EngineRecording.Event] {
        var missing = 0
        return log.map { e in
            if e.event == .lost { missing += (e.samples ?? 0) * Int(PowerplantDSP.sampleRate) / max(rate, 1) }
            var e = e
            e.taken = e.taken.map { $0 - missing }
            return e
        }
    }

    /// What the log says.
    static func steps(_ log: [EngineRecording.Event], rate: Int) -> [Step] {
        inTheFile(log, rate: rate).compactMap { e in
            let at = e.taken ?? 0
            switch e.event {
            case .tick, .window: return Step(at: at, what: .tick, isLoud: e.loud == true)
            case .tap: return MagCheckAssist.Position.allCases.first { "\($0)" == e.position }.map { Step(at: at, what: .tap($0)) }
            case .startOver: return Step(at: at, what: .startOver)
            case .gap: return e.isHole == true ? Step(at: at, what: .hole) : nil
            case .lost, .state, .result, .device, .end, .look, .air, .notice: return nil
            }
        }
    }

    /// Made-up taps, in seconds from the start, and a tick every half second.
    static func steps(taps: [(at: Double, position: MagCheckAssist.Position)], in sound: ReplaySound) -> [Step] {
        let hop = PowerplantDSP.hopLength
        let ticks = stride(from: hop, through: sound.samples.count, by: hop).map { Step(at: $0, what: .tick, isLoud: sound.isLoud(($0 - hop)..<$0)) }
        return (ticks + taps.map { Step(at: Int($0.at * PowerplantDSP.sampleRate), what: .tap($0.position)) }).sorted { $0.at < $1.at }
    }

    /// The same with every tick this many samples later, as iOS may do. What that changes is the listener's own reading noise,
    /// and no limit can be set finer than that.
    static func late(_ steps: [Step], by samples: Int) -> [Step] {
        var next = Int.max
        return steps.reversed().map { s in
            guard s.what == .tick else { next = s.at; return s }
            return Step(at: min(s.at + samples, next), what: .tick, isLoud: s.isLoud)
        }.reversed()
    }

    /// `scratch` is for the replay's own recording. The caller deletes it.
    static func play(_ folder: URL, scratch: URL) throws -> Outcome {
        guard let log = EngineRecording.readLog(folder), log.header.rate > 0 else { throw Problem.notARecording(folder) }
        let sound = try ReplaySound(folder.appendingPathComponent(EngineRecording.soundName))
        return play(sound, log.header, steps(log.events, rate: log.header.rate), before: log.events, keepsListening: true, scratch: scratch)
    }

    /// `keepsListening`: after the result of a mag check too. The pilot may have had the sound screen open, and then the recording
    /// went on. With made-up taps there is nothing to hear after the result.
    static func play(_ sound: ReplaySound, _ header: EngineRecording.Header, _ steps: [Step], before: [EngineRecording.Event] = [],
                     keepsListening: Bool = false, scratch: URL) -> Outcome {
        let recorder = EngineRecorder(directory: scratch.appendingPathComponent("recording \(UUID().uuidString)", isDirectory: true),
                                      minFreeBytes: 1, always: true)
        let mic = ReplayMicrophone(sound, keeping: recorder.raw), device = ReplayDevice(), start = device.now
        let flights = EngineFlightStore(directory: scratch.appendingPathComponent("flights", isDirectory: true))
        let listener = EngineListener(mic: mic, device: device, recorder: recorder, flight: EngineFlightMonitor(store: flights), isBuiltIn: true, inFlightAllowed: false)
        var a = AircraftProfile()
        a.callsign = header.callsign
        a.type = header.type
        a.powerplant = header.powerplant
        if header.kind == .magCheck { listener.beginMagCheck(a) }
        if keepsListening || header.kind != .magCheck { listener.beginWatching(a) }
        for s in steps {
            mic.play(to: s.at, isLoud: s.isLoud)
            device.now = start.addingTimeInterval(Double(s.at) / PowerplantDSP.sampleRate)
            switch s.what {
            case .tap(let p): listener.selectMag(p)
            case .startOver: listener.resetMagCheck()
            case .hole: mic.buffer.noteHole()
            case .tick: listener.tick()
            }
        }
        listener.shutdown()
        let after = EngineRecording.all(in: recorder.directory).reversed().compactMap { EngineRecording.readLog($0.folder) }.flatMap(\.events)
        return Outcome(header: header, before: inTheFile(before, rate: header.rate), after: after, summary: listener.magSummary, comb: listener.magComb)
    }
}

extension EngineReplay {
    /// The numbers of a flight (`EngineFlightLog`) through the watch of this checkout.
    struct Flight {
        struct Notice: Equatable { var at: Double, kind: EngineNotice.Kind, isSure: Bool }
        /// What the watch said in the app, and what it says now.
        var before: [Notice] = [], after: [EngineNotice] = []
        var looks: [EngineLook] = []

        var isSame: Bool {
            before.count == after.count && zip(before, after).allSatisfy { $0.kind == $1.kind && $0.isSure == $1.isSure && abs($0.at - $1.time) < 0.1 }
        }
    }

    /// nil: this engine is not watched in flight.
    static func fly(_ log: [EngineRecording.Event], _ engine: PowerplantSpec) -> Flight? {
        guard let map = EngineFlightWatch(spec: engine)?.map else { return nil }
        let watch = EngineWatch(spec: engine, map: map)
        var f = Flight()
        for e in log {
            switch e.event {
            case .air: watch.note(altitudeFt: e.feet, at: e.t)
            case .look:
                guard let look = EngineFlightLog.look(e, map: map) else { continue }
                if e.isMoved == true { watch.deviceMoved() }
                f.looks.append(look)
                if let n = watch.take(look, groundKt: e.knots).notice { f.after.append(n) }
            case .notice: if let kind = e.kind { f.before.append(.init(at: e.t, kind: kind, isSure: e.isSure == true)) }
            default: break
            }
        }
        return f
    }
}

/// A sound file as the listener gets it: 4 kHz.
final class ReplaySound {
    private(set) var samples: [Float] = []
    /// Of each tenth of a second in `samples`: was the microphone overdriven?
    private var loud: [Bool] = []
    private static let piece = Int(PowerplantDSP.sampleRate) / 10

    init(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url), format = file.processingFormat, sink = EngineCaptureBuffer()
        guard let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate / 10)),
              let intake = EngineIntake(from: format, to: sink, keeping: nil) else { throw EngineReplay.Problem.noSound(url) }
        var some = [Float](repeating: 0, count: sink.capacity)
        func take() {
            intake.take(block)
            let n = some.withUnsafeMutableBufferPointer { sink.drain(into: $0) }
            samples.append(contentsOf: some[0..<n.count])
            while loud.count * ReplaySound.piece < samples.count { loud.append(n.clipped) }
        }
        while file.framePosition < file.length {
            try file.read(into: block)
            take()
        }
        // The converter keeps the last 0.1 s back until more sound comes: silence gets it out.
        guard let ch = block.floatChannelData else { return }
        block.frameLength = block.frameCapacity
        for c in 0..<Int(format.channelCount) { ch[c].update(repeating: 0, count: Int(block.frameLength)) }
        take()
        samples.removeLast(max(0, samples.count - Int(Double(file.length) / format.sampleRate * PowerplantDSP.sampleRate)))
    }

    func isLoud(_ r: Range<Int>) -> Bool {
        let pieces = r.lowerBound / ReplaySound.piece..<max(r.lowerBound, r.upperBound - 1) / ReplaySound.piece + 1
        return loud[pieces.clamped(to: loud.indices)].contains(true)
    }
}

/// A recording in place of the microphone.
final class ReplayMicrophone: EngineMicrophone {
    let buffer = EngineCaptureBuffer()
    let raw: EngineRawBuffer?
    let rawRate = Int(PowerplantDSP.sampleRate)         // the replay keeps what the listener got
    let details = ["port": "replay"]
    private(set) var isRunning = false
    private let sound: ReplaySound
    private var place = 0

    init(_ sound: ReplaySound, keeping raw: EngineRawBuffer?) { self.sound = sound; self.raw = raw }

    func askPermission(for listener: EngineListener) {}
    func start() -> String? { isRunning = true; return nil }
    func stop(releasingSession: Bool) { isRunning = false }

    /// The sound up to this sample.
    func play(to end: Int, isLoud: Bool) {
        let end = min(end, sound.samples.count)
        guard isRunning, end > place else { return }
        sound.samples[place..<end].withUnsafeBufferPointer { buffer.write($0, clipped: isLoud); raw?.write($0) }
        place = end
    }
}

final class ReplayDevice: DeviceConditions {
    var now = Date(timeIntervalSinceReferenceDate: 0)
    func powerInputs() -> ListenerPowerPolicy.Inputs { ListenerPowerPolicy.Inputs() }
    func keepScreenOn(_ on: Bool) {}
}
