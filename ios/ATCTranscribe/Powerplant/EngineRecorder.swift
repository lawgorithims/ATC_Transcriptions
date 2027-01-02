import Foundation

/// Records what the listener hears, and what it makes of it (`EngineRecording`). One recording is one run of the
/// microphone. Only a test build has one (`Features.engineRecorder`).
///
/// It records everyone in the cabin, so it does nothing outside a test run, whose page says that it is recorded (`isOn`).
///
/// The audio thread puts the sound into `raw`. The listener calls `keepUp` on each of its ticks, and what came since the
/// last one goes into the file: no second timer wakes the device, and no other thread touches the files.
///
/// CODING STANDARD: Power of Ten. The sound goes through one buffer that is allocated once; every loop has a fixed
/// bound and every file call is checked. The log builds a few short strings per window: that is what a log is.
@MainActor
final class EngineRecorder {
    /// Shorter ones are deleted again: the microphone stopped at once.
    static let minSeconds = 3
    static let folderName = "Engine recordings"
    static let deviceEvery = 60.0           // seconds
    nonisolated static let minFreeBytes = 500_000_000
    /// The screen judges the sound by the last 5 s.
    static let recentTicks = 10
    private static let maxTries = 9
    private static let chunk = 48_000
    private static let maxProblemBytes = 100_000

    /// Where recordings are kept. A computer can get them from here too, in the Finder under Files.
    static var directory: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return documents.appendingPathComponent(folderName, isDirectory: true)
    }

    let raw = EngineRawBuffer()
    let directory: URL
    let maxSeconds: Int
    let minFreeBytes: Int
    /// The recording that is being made, and the one before it.
    private(set) var folder: URL?
    private(set) var last: URL?
    /// The recording with the result that the mag check shows: what the pilot notes there belongs to it. Another one can have
    /// been made since, of the sound screen.
    private(set) var withResult: URL?
    /// Why the last run of the microphone was not recorded, or not to its end. For the pilot to read.
    private(set) var problem: String?
    /// The test run that is open (`EngineTestRun`). It is in the first line of its recordings. The listener forgets it when its
    /// last screen closes.
    var run: String?
    /// Nothing but a test run is recorded: its page says so before the pilot starts it, and everyone in the cabin is in it.
    var isOn: Bool { run != nil || always }
    private let always: Bool
    private var wav: WavFile?
    private var log: FileHandle?
    private var scratch = [Int16](repeating: 0, count: EngineRecorder.chunk)
    private let encoder = EngineRecording.encoder()
    private var lastState: EngineRecording.Event?
    private var nextDevice = 0.0
    /// `EngineCaptureBuffer.passed` at the start and now, and whether the sound that was just taken was overdriven.
    private var origin = 0, passed = 0, isLoud = false
    private var quality = EngineRecording.Quality()
    /// The loudest sample since the last tick, and in each of the last ticks; and whether that sound was overdriven.
    private var tickPeak = 0
    private var recentPeaks = [Int](repeating: 0, count: EngineRecorder.recentTicks)
    private var recentLoud = [Bool](repeating: false, count: EngineRecorder.recentTicks)
    private var ticks = 0

    /// Everything is for tests: the app takes the defaults.
    init(directory: URL? = nil, maxSeconds: Int = 3_600, minFreeBytes: Int = EngineRecorder.minFreeBytes, always: Bool = false) {
        self.directory = directory ?? EngineRecorder.directory
        self.always = always
        self.maxSeconds = maxSeconds
        self.minFreeBytes = minFreeBytes
        assert(EngineRecorder.minSeconds < maxSeconds)
        assert(scratch.count == EngineRecorder.chunk)
    }

    var isRecording: Bool { wav != nil }
    /// Whole seconds recorded so far; nil when nothing is being recorded.
    var seconds: Int? {
        guard let wav else { return nil }
        return wav.count / wav.rate
    }

    // MARK: start and end

    /// The microphone runs. `passed`: see `EngineCaptureBuffer`.
    func begin(kind: EngineRecording.Kind, _ a: AircraftProfile, _ spec: PowerplantSpec, rate: Int, microphone: [String: String], passed: Int) {
        assert(!isRecording, "the listener ends one before the next")
        problem = nil
        last = nil
        guard isOn else { return }          // the only place that opens a file for sound
        guard hasRoom else { giveUp("less than 0.5 GB is free on this device", a); return }
        let header = EngineRecording.Header(app: EngineRecorder.app, device: EngineRecorder.device, kind: kind, callsign: a.callsign,
                                            type: a.type, powerplant: spec, rate: rate, microphone: microphone,
                                            about: run.map { ["run": $0, "aircraft": a.id.uuidString] } ?? [:])  // p10: alloc-ok once per recording
        guard let folder = EngineRecorder.makeFolder(header, in: directory),
              let wav = WavFile(path: folder.appendingPathComponent(EngineRecording.soundName).path, rate: rate),
              let log = EngineRecorder.openLog(folder) else { giveUp("the files could not be made", a); return }
        self.folder = folder
        self.wav = wav
        self.log = log
        lastState = nil
        nextDevice = 0
        origin = passed
        self.passed = passed
        quality = EngineRecording.Quality()
        ticks = 0
        tickPeak = 0
        writeLine(header)
        assert(isRecording)
    }

    /// "Obelisk 1.0.1 (123), 6eea501": the last part is the commit that it was built from.
    static let app: String = {
        func of(_ key: String) -> String? { Bundle.main.object(forInfoDictionaryKey: key) as? String }
        let version = "Obelisk \(of("CFBundleShortVersionString") ?? "?") (\(of("CFBundleVersion") ?? "?"))"  // p10: alloc-ok once per app
        let source = of("ObeliskSource") ?? ""
        return source.isEmpty || source.hasPrefix("$") ? version : version + ", " + source       // "$": nobody set it
    }()

    /// "iPad16,3 Version 26.1 (Build 23B85)"
    static let device: String = {
        var u = utsname()
        guard uname(&u) == 0 else { return "?" }
        let model = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }  // p10: alloc-ok once per app
        return "\(model) \(ProcessInfo.processInfo.operatingSystemVersionString)"  // p10: alloc-ok once per app
    }()

    /// The microphone stopped, or will not be recorded any longer. A short recording is deleted, and leaves a line in the list
    /// of problems unless it was the pilot who ended it.
    func end(_ why: @autoclosure () -> String, isProblem: Bool) {
        defer { raw.reset() }       // also while nothing is recorded: the microphone fills it all the same
        guard let folder, let wav else { return }
        moveSound()
        let reason = why(), blocks = raw.blocks
        note(.init(event: .end, why: reason, quality: quality, blocks: blocks.map { [$0.lowerBound, $0.upperBound] }))  // p10: alloc-ok once per recording
        let isShort = wav.count < EngineRecorder.minSeconds * wav.rate
        wav.close()
        try? log?.close()
        self.wav = nil
        log = nil
        self.folder = nil
        if isShort { try? FileManager.default.removeItem(at: folder) } else { last = folder }
        if isShort && isProblem { writeProblem("\(folder.lastPathComponent), deleted after \(wav.count) samples: \(reason)") }  // p10: alloc-ok once per recording
        assert(!isRecording)
    }

    private func giveUp(_ why: String, _ a: AircraftProfile) {
        problem = "Not recording: " + why + "."
        missed(why, a)
    }

    /// The microphone does not run although a screen is open that listens. Without a line about it nobody can tell at home why a
    /// recording is missing.
    func missed(_ why: String, _ a: AircraftProfile?) {
        guard isOn else { return }
        let callsign = a?.callsign ?? ""
        writeProblem("\(Date().formatted(.iso8601)) \(callsign.isEmpty ? a?.type ?? "?" : callsign): \(why)")  // p10: alloc-ok once per problem
    }

    private func writeProblem(_ line: String) {
        let url = directory.appendingPathComponent(EngineRecording.problemsName)
        guard EngineRecorder.makeDirectory(directory) else { return }
        if !FileManager.default.fileExists(atPath: url.path) { _ = FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let file = try? FileHandle(forWritingTo: url), let end = try? file.seekToEnd() else { return }
        if end < EngineRecorder.maxProblemBytes { try? file.write(contentsOf: Data((line + "\n").utf8)) }  // p10: alloc-ok once per problem
        try? file.close()
        assert(!line.isEmpty)
    }

    /// The mag check starts from nothing, so there is no result to note anything about.
    func forgetResult() { withResult = nil }

    /// On the disk of the recordings; nil when the system does not say.
    static var freeBytes: Int? { freeBytes(at: directory) }

    /// The plain number leaves out what iOS would clear for a file that the user asked for. That one takes many times longer to
    /// find out, so it is asked for only when the plain number is small.
    private static func freeBytes(at directory: URL) -> Int? {
        let volume = directory.deletingLastPathComponent()
        let plain = (try? volume.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
        if let plain, plain >= 2 * EngineRecorder.minFreeBytes { return plain }
        guard let important = (try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        else { return plain }
        return max(plain ?? 0, Int(clamping: important))
    }

    /// True too when nobody knows: a write that fails ends the recording.
    private var hasRoom: Bool {
        assert(minFreeBytes > 0)
        guard let free = EngineRecorder.freeBytes(at: directory) else { return true }
        return free >= minFreeBytes
    }

    /// The one for all recordings. They are in no backup: one can be hundreds of megabytes.
    private static func makeDirectory(_ directory: URL) -> Bool {
        var all = directory, values = URLResourceValues()
        values.isExcludedFromBackup = true
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return false }
        try? all.setResourceValues(values)
        return true
    }

    /// "2026-12-30 14.32.05 N12345 mag check"
    static func makeFolder(_ h: EngineRecording.Header, in directory: URL) -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let who = (h.callsign.isEmpty ? h.type : h.callsign).filter { $0.isLetter || $0.isNumber || $0 == "-" }  // p10: alloc-ok once per recording
        let name = f.string(from: h.started) + (who.isEmpty ? "" : " ") + who + " " + h.kind.rawValue
        guard makeDirectory(directory) else { return nil }
        for i in 1...EngineRecorder.maxTries {
            let folder = directory.appendingPathComponent(i == 1 ? name : name + " \(i)", isDirectory: true)  // p10: alloc-ok once per recording
            if (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)) != nil { return folder }
        }
        return nil
    }

    static func openLog(_ folder: URL) -> FileHandle? {
        let url = folder.appendingPathComponent(EngineRecording.logName)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return nil }
        return try? FileHandle(forWritingTo: url)
    }

    // MARK: while it runs

    /// On every tick of the listener, right after it took the sound. `passed`: see `EngineCaptureBuffer`.
    func keepUp(_ passed: Int, clipped: Bool) {
        guard let wav else { return }
        assert(passed >= self.passed)
        self.passed = passed
        isLoud = clipped
        moveSound()
        recentPeaks[ticks % EngineRecorder.recentTicks] = tickPeak
        recentLoud[ticks % EngineRecorder.recentTicks] = clipped
        ticks += 1
        tickPeak = 0
        if !wav.isGood { stopEarly("the sound could not be written")
        } else if wav.count >= maxSeconds * wav.rate { stopEarly("an hour is recorded")
        } else if Double(wav.count) / Double(wav.rate) >= nextDevice && !hasRoom { stopEarly("less than 0.5 GB is free") }
    }

    private func stopEarly(_ why: String) {
        assert(isRecording)
        problem = "The recording ended: " + why + "."
        end(why, isProblem: true)
    }

    /// How the sound of the last seconds is; nil while nothing is recorded, or not long enough to say.
    var sound: EngineRecording.Quality.Verdict? {
        guard isRecording, ticks >= 4 else { return nil }
        var peak = 0, loud = 0
        for i in 0..<min(ticks, EngineRecorder.recentTicks) {
            peak = max(peak, recentPeaks[i])
            if recentLoud[i] { loud += 1 }
        }
        assert(peak >= 0 && loud <= EngineRecorder.recentTicks)
        return EngineRecording.Quality(windows: EngineRecorder.recentTicks, tooLoud: loud, peak: Double(peak) / 32_768).verdict
    }

    /// From the audio thread's buffer into the file. The buffer holds 8 s, so this ends after a few pieces.
    private func moveSound() {
        guard let wav else { return }
        for _ in 0...(raw.capacity / scratch.count) {
            let (n, lost, gap, isHole) = scratch.withUnsafeMutableBufferPointer { raw.take(into: $0) }
            if lost > 0 { note(.init(event: .lost, samples: lost)) }
            if gap > 0 { note(.init(event: .gap, samples: gap, isHole: isHole)) }
            guard n > 0 else { return }
            for i in 0..<n { tickPeak = max(tickPeak, abs(Int(scratch[i]))) }
            quality.peak = max(quality.peak, Double(tickPeak) / 32_768)
            let ok = scratch.withUnsafeBufferPointer { wav.append(UnsafeBufferPointer(rebasing: $0[0..<n])) }  // p10: alloc-ok a file
            guard ok else { return }        // `keepUp` ends the recording
        }
        assert(wav.count >= 0)
    }

    // MARK: the log

    /// Right after the listener forgot what it had heard, so that the log knows from where on the sound counts.
    func tapped(_ p: MagCheckAssist.Position, _ passed: Int) {
        self.passed = passed
        moveSound()
        note(.init(event: .tap, position: "\(p)"))  // p10: alloc-ok once per tap
    }

    func startedOver() {
        moveSound()
        note(.init(event: .startOver))
    }

    /// The listener took sound, and there was no window to analyze yet.
    func ticked() { note(.init(event: .tick, loud: isLoud ? true : nil)) }

    func heard(_ r: EngineWindowResult) {
        func tenths(_ v: Double) -> Double? { v.isFinite ? (v * 10).rounded() / 10 : nil }
        assert(!r.isMeasured || r.confidence.isFinite)
        quality.windows += 1
        if r.clipped { quality.tooLoud += 1 }
        if r.isMeasured && r.confidence >= EngineWindowState.minConfidence { quality.heard += 1 }
        note(.init(event: .window, rpm: tenths(r.rpm), confidence: r.confidence.isFinite ? (r.confidence * 100).rounded() / 100 : nil,
                   between: tenths(r.horDB), floor: tenths(r.floorDB), fire: tenths(r.fireDB), clipped: r.clipped, loud: isLoud ? true : nil))
    }

    /// What the mag check shows, when it changed.
    func shows(_ m: MagCheckAssist, restart: EngineListener.MagRestart?) {
        guard isRecording else { return }
        var e = EngineRecording.Event(event: .state, isRead: m.isRead)
        e.position = m.position.map { "\($0)" }  // p10: alloc-ok a test build's log, twice a second
        e.wait = m.isOverdue ? "overdue" : m.wait.map { "\($0)" }  // p10: alloc-ok a test build's log, twice a second
        e.restart = restart.map { "\($0)" }  // p10: alloc-ok a test build's log, twice a second
        e.readings = MagCheckAssist.Position.allCases.map { m.rpm($0).isFinite ? Int(m.rpm($0).rounded()) : nil }  // p10: alloc-ok a test build's log, twice a second
        guard e != lastState else { return }
        lastState = e
        note(e)
        assert(lastState != nil)
    }

    func got(_ s: MagCheckAssist.Summary, _ c: MagCheckAssist.Comb?) {
        func pair(_ r: MagCheckAssist.MagReading) -> [Int] { [Int(r.both), Int(r.rpm)] }
        assert(s.left.both.isFinite && s.right.both.isFinite)
        let rises = c.map { [$0.riseDB[1], $0.riseDB[2]].map { $0.isFinite ? $0 : nil } }  // p10: alloc-ok once per check
        note(.init(event: .result, verdict: MagCheckWords.verdict(s), left: pair(s.left), right: pair(s.right),
                   both: Int(s.lastReading.both), closing: "\(s.closing)",  // p10: alloc-ok once per check
                   findings: s.findings.map(MagCheckWords.brief), rises: rises, isBothRougher: c?.isBothRougher))  // p10: alloc-ok once per check
        withResult = folder
    }

    /// Battery and heat, once a minute.
    func device(_ i: ListenerPowerPolicy.Inputs) {
        guard let wav, Double(wav.count) / Double(wav.rate) >= nextDevice else { return }
        nextDevice += EngineRecorder.deviceEvery
        note(.init(event: .device, battery: i.batteryLevel < 0 ? nil : Int((100 * i.batteryLevel).rounded()), charging: i.charging,
                   heat: i.thermal.rawValue))
        assert(nextDevice > 0)
    }

    private func note(_ event: EngineRecording.Event) {
        guard let wav else { return }
        var e = event
        e.t = (Double(wav.count) / Double(wav.rate) * 1e6).rounded() / 1e6       // finer than one sample
        e.taken = passed - origin
        writeLine(e)
        assert(e.t >= 0)
    }

    private func writeLine<T: Encodable>(_ line: T) {
        guard let log, var data = try? encoder.encode(line) else { return }
        data.append(UInt8(ascii: "\n"))  // p10: alloc-ok a test build's log, twice a second
        do { try log.write(contentsOf: data) } catch { problem = "The recording's log could not be written." }
    }
}
