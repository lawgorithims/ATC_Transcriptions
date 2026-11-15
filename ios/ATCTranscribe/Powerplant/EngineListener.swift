import Foundation
import UIKit
import AVFoundation

/// What the listener needs from the rest of the app, read on each tick. A protocol rather than
/// stored closures (Power of Ten rule 9); `AppModel` conforms.
@MainActor
protocol EngineListenerContext: AnyObject {
    /// Ground speed says the aircraft is flying.
    var engineListenerAirborne: Bool { get }
    /// The aircraft to monitor in flight, with a valid powerplant, or nil.
    var engineListenerAircraft: AircraftProfile? { get }
    /// Another feature (live transcription) holds the microphone.
    var engineListenerMicBusy: Bool { get }
}

/// An in-flight advisory the banner shows. Advisory wording only: the app cannot see inside the
/// engine, it can only say the sound changed against this aircraft's own baseline.
struct EngineSoundAlert: Equatable {
    let aircraftID: UUID
    let z: Double
    let rpm: Double
    let since: Date
}

/// Runs the engine listener: owns the microphone capture, the analysis pipeline, the per-aircraft
/// baseline, the mag-check assist and the battery policy. Two modes:
///  - **Mag check** while the run-up sheet is open: continuous, no baseline learning (a run-up on
///    the ground sounds different from cruise).
///  - **In flight** when the pilot has switched it on and the aircraft is airborne: duty-cycled by
///    `ListenerPowerPolicy`, learning the baseline from windows judged normal.
///
/// Driven by one timer: every 0.5 s while the microphone is open, every 5 s otherwise. The timer
/// drains the capture buffer, so the audio thread never calls into this class.
///
/// CODING STANDARD: Power of Ten. Buffers are allocated when an aircraft is chosen, not per tick.
/// The microphone restart count is bounded per session. Loops are bounded by fixed constants.
@MainActor
final class EngineListener: ObservableObject {
    enum Status: Equatable {
        case off
        case listening
        /// Microphone off between duty-cycle windows, or not airborne.
        case waiting
        case paused(ListenerPowerPolicy.PauseReason)
        case unavailable(String)
    }

    static let activeTick: TimeInterval = 0.5
    static let quietTick: TimeInterval = 5
    static let maxMicStarts = 20
    static let saveEvery: TimeInterval = 300
    static let clearAfterNormalWindows = 20
    static let snoozeSeconds: TimeInterval = 600
    static let inFlightKey = "atc.engineListener.inFlight"

    @Published private(set) var status: Status = .off
    @Published private(set) var latest: EngineWindowResult?
    @Published private(set) var assessment: EngineSoundAssessment?
    @Published private(set) var alert: EngineSoundAlert?
    @Published private(set) var baselineWindows = 0
    @Published private(set) var magCounts = [0, 0, 0]
    @Published private(set) var magSummary: MagCheckAssist.Summary?
    @Published private(set) var magComb: MagCheckAssist.Comb?
    /// Bumped once per analysed window; views redraw from `display` when it changes. The frame is a
    /// class read in place, so publishing it copies nothing.
    @Published private(set) var displayRevision = 0
    let display = EngineDisplayFrame()
    @Published var magPosition: MagCheckAssist.Position = .both
    @Published var inFlightEnabled = UserDefaults.standard.bool(forKey: EngineListener.inFlightKey) {
        didSet { UserDefaults.standard.set(inFlightEnabled, forKey: EngineListener.inFlightKey); tick() }
    }

    /// One listener per app, like `EntitlementStore.shared`: the views that read it are presented
    /// from sheets in several places, and a missing environment object is a crash.
    static let shared = EngineListener()

    weak var context: EngineListenerContext?
    private let store: PowerplantBaselineStore
    private let captureBuffer = EngineCaptureBuffer()
    private let mic: EngineMicCapture
    private var scratch = [Float](repeating: 0, count: EngineCaptureBuffer.defaultCapacity)
    private var pipeline: EngineSoundPipeline?
    private var aircraft: AircraftProfile?
    /// The pipeline was built for a mag check (empty baseline, never saved).
    private var pipelineForMag = false
    private var magAircraft: AircraftProfile?
    /// The engine-sound screen is open: the pilot is looking, so listen continuously (like a mag check).
    private var watchAircraft: AircraftProfile?
    private var magAssist = MagCheckAssist()
    private var timer: Timer?
    private var timerInterval: TimeInterval = 0
    private var monitoringSince = Date()
    private var lastSave = Date()
    private var micStarts = 0
    private var normalRun = 0
    private var snoozedUntil = Date.distantPast
    private var foreground = true

    init(store: PowerplantBaselineStore = PowerplantBaselineStore()) {
        self.store = store
        mic = EngineMicCapture(buffer: captureBuffer)
        assert(scratch.count == captureBuffer.capacity)
    }

    // MARK: - Pilot actions

    /// Open the run-up mag check for this aircraft. Returns false when it cannot run (feature not
    /// built in, or no valid powerplant on the profile).
    @discardableResult
    func beginMagCheck(_ a: AircraftProfile) -> Bool {
        guard Features.engineListener, let spec = a.powerplant, spec.isValid else { return false }
        magAircraft = a
        magAssist = MagCheckAssist()
        magPosition = .both
        publishMag()
        if AVAudioApplication.shared.recordPermission == .undetermined {
            AVAudioApplication.requestRecordPermission { _ in Task { @MainActor [weak self] in self?.tick() } }
        }
        micStarts = 0
        tick()
        assert(magAircraft != nil)
        return true
    }

    func endMagCheck() {
        guard magAircraft != nil else { return }
        magAircraft = nil
        tick()
        assert(magAircraft == nil)
    }

    /// Start the mag check over (the pilot re-ran the run-up).
    func resetMagCheck() {
        guard magAircraft != nil else { return }
        magAssist = MagCheckAssist()
        magPosition = .both
        publishMag()
    }

    /// Compare the three positions. nil until each has enough steady windows. Computed on demand,
    /// once per run-up, not per window.
    @discardableResult
    func finishMagCheck() -> MagCheckAssist.Summary? {
        guard magAircraft != nil else { return nil }
        magSummary = magAssist.summary()
        magComb = magAssist.comb()
        return magSummary
    }

    /// The engine-sound screen opened for this aircraft. Listening is continuous while it is open,
    /// on the ground too: the pilot asked to see the sound. Returns false when it cannot run.
    @discardableResult
    func beginWatching(_ a: AircraftProfile) -> Bool {
        guard Features.engineListener, let spec = a.powerplant, spec.isValid else { return false }
        watchAircraft = a
        if AVAudioApplication.shared.recordPermission == .undetermined {
            AVAudioApplication.requestRecordPermission { _ in Task { @MainActor [weak self] in self?.tick() } }
        }
        tick()
        assert(watchAircraft != nil)
        return true
    }

    func endWatching() {
        guard watchAircraft != nil else { return }
        watchAircraft = nil
        tick()
        assert(watchAircraft == nil)
    }

    /// The aircraft the listener is working on now (for the screen's title), or nil.
    var activeAircraft: AircraftProfile? { aircraft }

    /// Windows in the alert's persistence history, and each one's flag, oldest first.
    var persistenceCount: Int { pipeline?.monitor.recentCount ?? 0 }
    func persistenceFlag(_ i: Int) -> Bool? { pipeline?.monitor.recentFlag(i) }

    /// Hide the in-flight banner for 10 minutes. Monitoring continues.
    func snoozeAlert() {
        snoozedUntil = Date().addingTimeInterval(EngineListener.snoozeSeconds)
        alert = nil
        assert(snoozedUntil > Date())
    }

    /// Forget an aircraft's learned baseline (after engine work, a new prop, a new mount).
    func relearn(_ a: AircraftProfile) {
        store.remove(aircraft: a.id)
        guard let current = aircraft, current.id == a.id, let spec = a.powerplant else { return }
        pipeline = EngineSoundPipeline(spec: spec)
        baselineWindows = 0
        assert(pipeline == nil || pipeline?.monitor.baseline == PowerplantBaseline())
    }

    /// The listener runs only while the app is in front: an EFB in a flight bag is not listening to
    /// anything useful, and a microphone held in the background is the costliest thing it could do.
    func setForeground(_ active: Bool) {
        guard active != foreground else { return }
        foreground = active
        if !active { saveBaseline() }
        tick()
    }

    /// The app is going away: save and release the microphone.
    func shutdown() {
        saveBaseline()
        stopMic()
        timer?.invalidate(); timer = nil
        status = .off
        assert(!mic.isRunning)
    }

    // MARK: - Tick

    /// Re-evaluate everything. Called by the timer and on any pilot action.
    func tick() {
        guard Features.engineListener else { status = .off; return }
        let target = magAircraft ?? watchAircraft ?? (inFlightEnabled ? context?.engineListenerAircraft : nil)
        guard let target, let spec = target.powerplant, spec.isValid else { stand(down: .off); return }
        choose(target, spec: spec)
        guard foreground else { stand(down: .waiting); return }
        if context?.engineListenerMicBusy == true {
            stand(down: .unavailable("The microphone is in use for live transcription."))
            return
        }
        switch ListenerPowerPolicy.decide(policyInputs()) {
        case .listen: listen()
        case .idle: stand(down: .waiting)
        case .paused(let why): stand(down: .paused(why))
        }
        if Date().timeIntervalSince(lastSave) > EngineListener.saveEvery { saveBaseline() }
        assert(pipeline != nil)
    }

    private func policyInputs() -> ListenerPowerPolicy.Inputs {
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        var i = ListenerPowerPolicy.Inputs()
        i.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        i.thermal = ProcessInfo.processInfo.thermalState
        i.batteryLevel = device.batteryLevel
        i.charging = device.batteryState == .charging || device.batteryState == .full
        i.airborne = context?.engineListenerAirborne ?? false
        i.magCheckOpen = magAircraft != nil || watchAircraft != nil     // the pilot is looking
        i.suspicious = pipeline?.monitor.anyFlagged ?? false
        i.elapsed = Date().timeIntervalSince(monitoringSince)
        assert(i.batteryLevel <= 1)
        return i
    }

    /// Switch pipelines when the aircraft (or its powerplant) changes, saving the old baseline.
    private func choose(_ a: AircraftProfile, spec: PowerplantSpec) {
        let forMag = magAircraft != nil
        if let current = aircraft, current.id == a.id, current.powerplant == spec, pipeline != nil,
           pipelineForMag == forMag { return }
        saveBaseline()
        stopMic()
        aircraft = a
        pipelineForMag = forMag
        let learnt = forMag ? PowerplantBaseline() : store.load(aircraft: a.id, spec: spec)
        pipeline = EngineSoundPipeline(spec: spec, baseline: learnt)
        display.reset()
        displayRevision += 1
        monitoringSince = Date()
        alert = nil
        normalRun = 0
        assert(pipeline != nil, "spec was validated by the caller")
    }

    private func listen() {
        if !mic.isRunning {
            guard micStarts < EngineListener.maxMicStarts else {
                stand(down: .unavailable("The microphone keeps stopping. Close and reopen to try again."))
                return
            }
            micStarts += 1
            captureBuffer.reset()
            pipeline?.resetAudio()
            if let problem = mic.start() { stand(down: .unavailable(problem)); return }
        }
        status = .listening
        schedule(EngineListener.activeTick)
        drainAndAnalyse()
        assert(mic.isRunning || status != .listening)
    }

    private func stand(down s: Status) {
        stopMic()
        status = s
        // Off still ticks slowly while in-flight monitoring is on: the pilot may file a flight later.
        schedule(s == .off && !inFlightEnabled ? 0 : EngineListener.quietTick)
        if s == .off { saveBaseline(); aircraft = nil; pipeline = nil; latest = nil; assessment = nil }
        assert(!mic.isRunning)
    }

    private func stopMic() {
        guard mic.isRunning else { return }
        mic.stop()
        captureBuffer.reset()
        pipeline?.resetAudio()
    }

    private func schedule(_ interval: TimeInterval) {
        guard interval != timerInterval else { return }
        timer?.invalidate()
        timer = nil
        timerInterval = interval
        guard interval > 0 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer?.tolerance = interval * 0.2      // let iOS coalesce wake-ups
    }

    // MARK: - Analysis

    private func drainAndAnalyse() {
        guard let pipeline else { return }
        let inMag = magAircraft != nil
        // Learn only in flight: a ground run-up, or the screen opened on the ramp, sounds different.
        let learn = !inMag && (context?.engineListenerAirborne ?? false)
        let (n, clipped, overflowed) = scratch.withUnsafeMutableBufferPointer { captureBuffer.drain(into: $0) }
        if overflowed { pipeline.resetAudio() }
        guard n > 0 else { return }
        let out = scratch.withUnsafeBufferPointer {
            pipeline.feed(UnsafeBufferPointer(rebasing: $0[0..<n]), clipped: clipped, learn: learn)
        }
        guard let out else { return }
        let (r, a) = out
        latest = r
        assessment = a
        pipeline.analyzer.render(into: display, result: r, baseline: pipeline.monitor.baseline)
        displayRevision &+= 1
        if inMag {
            magAssist.record(r, at: magPosition, frame: display)
            publishMagCounts()
        } else {
            if learn { judge(a, r) }     // no in-flight alert from a screen opened on the ground
            baselineWindows = pipeline.monitor.baseline.windows(near: r.rpm)
        }
        assert(n <= scratch.count)
    }

    private func judge(_ a: EngineSoundAssessment, _ r: EngineWindowResult) {
        guard let id = aircraft?.id else { return }
        switch a {
        case .differsFromBaseline(let z):
            normalRun = 0
            guard Date() >= snoozedUntil else { return }
            if alert == nil { alert = EngineSoundAlert(aircraftID: id, z: z, rpm: r.rpm, since: Date()) }
        case .normal:
            normalRun += 1
            if normalRun >= EngineListener.clearAfterNormalWindows { alert = nil }
        case .noAssessment:
            break
        }
        assert(normalRun >= 0)
    }

    /// Per-hop: update counts in place (no array built per window).
    private func publishMagCounts() {
        assert(magCounts.count == MagCheckAssist.Position.right.rawValue + 1)
        for i in 0...MagCheckAssist.Position.right.rawValue {
            guard let p = MagCheckAssist.Position(rawValue: i) else { continue }
            let n = magAssist.sampleCount(p)
            if magCounts[i] != n { magCounts[i] = n }
        }
    }

    private func publishMag() {
        publishMagCounts()
        magSummary = nil
        magComb = nil
    }

    private func saveBaseline() {
        lastSave = Date()
        guard !pipelineForMag, let a = aircraft, let spec = a.powerplant, let p = pipeline else { return }
        store.save(p.monitor.baseline, aircraft: a.id, spec: spec)
    }
}
