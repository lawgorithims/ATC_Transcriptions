import Foundation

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

/// The microphone as the listener sees it. `EngineMicCapture` is the only one in the app; tests hand
/// the listener one that plays simulated engines.
protocol EngineMicrophone: AnyObject {
    /// Where captured sound lands, 4 kHz mono.
    var buffer: EngineCaptureBuffer { get }
    /// Where the same sound lands as it came, for a recording; nil in a build that does not record.
    var raw: EngineRawBuffer? { get }
    /// Samples per second in `raw`, once it has started.
    var rawRate: Int { get }
    /// What the system says about the microphone in use, for a recording.
    var details: [String: String] { get }
    var isRunning: Bool { get }
    /// Ask for microphone access if the pilot has never been asked, then tick `listener` with the answer.
    func askPermission(for listener: EngineListener)
    /// nil on success, or why it could not start (for the pilot to read).
    func start() -> String?
    /// Also called for a microphone that stopped by itself: it still holds the audio session. Keep the
    /// session when another feature is using it: releasing it would stop that feature's sound too.
    func stop(releasingSession: Bool)
}

/// The clock and the state of the device, read on each tick. `SystemDeviceConditions` is the only one in
/// the app; tests use one whose clock they move themselves.
@MainActor
protocol DeviceConditions: AnyObject {
    /// Never jumps, so only the time between two readings means anything.
    var now: Date { get }
    /// Battery, heat and Low Power Mode. The listener fills in the rest.
    func powerInputs() -> ListenerPowerPolicy.Inputs
    /// The device must not lock itself: that ends the listening.
    func keepScreenOn(_ on: Bool)
}

/// An in-flight advisory the banner shows. Advisory wording only: the app cannot see inside the
/// engine, it can only say the sound changed against this aircraft's own baseline.
struct EngineSoundAlert: Equatable {
    let aircraftID: UUID
    let z: Double
    let rpm: Double
}

/// Runs the engine listener: owns the microphone capture, the analysis pipeline, the per-aircraft
/// baseline, the mag-check assist and the battery policy. Three modes:
///  - **Mag check** while the run-up sheet is open: continuous, and RPM is searched only where the
///    selected switch position can put it.
///  - **Sound screen** while it is open: continuous, and RPM is searched from idle to redline in every
///    window, because the pilot may be moving the throttle.
///  - **In flight** when the pilot has switched it on and the aircraft is airborne: duty-cycled by
///    `ListenerPowerPolicy`, learning the baseline from windows judged normal. Only in a build where
///    `Features.engineInFlightListening` is on. Without it nothing is learned, judged or alerted, in
///    any mode.
///
/// Driven by one timer: every 0.5 s while the microphone is open, every 5 s while it waits to open it, off
/// when there is nothing to listen for. The timer drains the capture buffer, so the audio thread never
/// calls into this class.
///
/// CODING STANDARD: Power of Ten. Buffers are allocated when an aircraft is chosen, not per tick.
/// Microphone restarts are bounded: after `maxMicStarts` in a row that brought no sound, one every
/// `micRetrySeconds`. One that runs but brings nothing for `maxSilentTicks` is restarted too. Loops are
/// bounded by fixed constants.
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
    static let micRetrySeconds: TimeInterval = 60
    static let maxSilentTicks = 8           // 4 s
    static let saveEvery: TimeInterval = 300
    static let clearAfterNormalWindows = 20
    static let snoozeSeconds: TimeInterval = 600
    static let inFlightKey = "atc.engineListener.inFlight"

    @Published private(set) var status: Status = .off
    @Published private(set) var latest: EngineWindowResult?
    @Published private(set) var assessment: EngineSoundAssessment?
    @Published private(set) var alert: EngineSoundAlert?
    @Published private(set) var baselineWindows = 0
    /// Why a mag check that was under way needs BOTH tapped again.
    enum MagRestart: Equatable {
        /// The microphone stopped, and nobody knows what the throttle did meanwhile.
        case interrupted
        /// RPM moved away from the BOTH that was read.
        case rpmChanged
        /// The engine was not heard for a while.
        case notHeard
        /// It fell very far, or the engine was quiet, on a mag (`magUnfinished`).
        case fellFar
    }

    /// The mag position the pilot last tapped; nil until the first tap, once the run is over, and while
    /// `magRestart` says why BOTH has to be tapped again.
    @Published private(set) var magPosition: MagCheckAssist.Position?
    /// RPM read in each mag position, whole RPM; nil until it has a reading.
    @Published private(set) var magRPM: [Int?] = [nil, nil, nil]
    /// The selected mag position has a reading from after its last tap: the pilot can move on.
    @Published private(set) var magHeld = false
    /// Why the selected position has no check mark yet, when it takes more than holding steady.
    @Published private(set) var magWait: MagCheckAssist.Wait?
    @Published private(set) var magRestart: MagRestart?
    /// The mag that has to be read again, because RPM was not the same after it.
    @Published private(set) var magAgain: MagCheckAssist.Position?
    /// The last mag that was left before it was read: the engine may have quit on it. `.both` when nobody knows which mag it was.
    @Published private(set) var magUnfinished: MagCheckAssist.Position?
    /// BOTH is read, and the engine may have quit since then, before a mag was tapped.
    @Published private(set) var magMayHaveQuit = false
    /// A mag check has not heard the engine for a while.
    @Published private(set) var isEngineUnheard = false
    /// The selected mag has not been read for so long that the switch should go back to BOTH.
    @Published private(set) var isMagOverdue = false
    @Published private(set) var magSummary: MagCheckAssist.Summary?
    @Published private(set) var magComb: MagCheckAssist.Comb?
    /// Bumped once per analysed window, and when `display` is cleared; views redraw from it when it changes.
    /// The frame is a class read in place, so publishing it copies nothing.
    @Published private(set) var displayRevision = 0
    let display = EngineDisplayFrame()
    /// Seconds of the recording that is being made; nil when nothing is being recorded.
    @Published private(set) var recordedSeconds: Int?
    /// How the sound that is being recorded is: a clock alone says nothing about that.
    @Published private(set) var recordedSound: EngineRecording.Quality.Verdict?
    /// Why nothing is being recorded, or no longer.
    @Published private(set) var recorderProblem: String?
    @Published var inFlightEnabled = UserDefaults.standard.bool(forKey: EngineListener.inFlightKey) {
        didSet { UserDefaults.standard.set(inFlightEnabled, forKey: EngineListener.inFlightKey); tick() }
    }

    /// One listener per app, like `EntitlementStore.shared`: the views that read it are presented
    /// from sheets in several places, and a missing environment object is a crash.
    static let shared = EngineListener()

    weak var context: EngineListenerContext?
    private let isBuiltIn: Bool
    private let inFlightAllowed: Bool
    private let store: PowerplantBaselineStore
    private let mic: EngineMicrophone
    private let device: DeviceConditions
    /// Only in a test build (`Features.engineRecorder`), and it does nothing until the pilot chose it.
    let recorder: EngineRecorder?
    private var scratch: [Float]
    private var pipeline: EngineSoundPipeline?
    private var aircraft: AircraftProfile?
    /// The pipeline was built for a mag check (empty baseline, never saved).
    private var pipelineForMag = false
    private var magAircraft: AircraftProfile?
    /// The engine-sound screen is open: the pilot is looking, so listen continuously (like a mag check).
    private var watchAircraft: AircraftProfile?
    private var magAssist = MagCheckAssist()
    private var timer: Timer?
    /// Seconds between ticks now; 0 when the timer is off.
    private(set) var tickInterval: TimeInterval = 0
    /// When this began, or when the pilot last did something (`isForgotten`).
    private var monitoringSince: Date
    private var lastSave: Date
    /// Microphone starts since the last one that brought enough sound for a reading.
    private var micStarts = 0
    /// Windows heard since the microphone started, up to a reading's worth.
    private var windowsSinceStart = 0
    private var lastMicStart = Date.distantPast
    private var micProblem = EngineListener.micStopped
    /// Ticks in a row in which a running microphone brought nothing.
    private var silentTicks = 0
    private var normalRun = 0
    private var snoozedUntil = Date.distantPast
    private var foreground = true

    private static let micStopped = "The microphone keeps stopping."
    private static let micSilent = "No sound is coming from the microphone."

    /// Everything after `store` is for tests: the app always takes the defaults, so the microphone and
    /// the build's own switches decide.
    init(store: PowerplantBaselineStore = PowerplantBaselineStore(), mic: EngineMicrophone? = nil,
         device: DeviceConditions? = nil, recorder: EngineRecorder? = nil, isBuiltIn: Bool = Features.engineListener,
         inFlightAllowed: Bool = Features.engineInFlightListening) {
        self.store = store
        self.recorder = recorder ?? (mic == nil && Features.engineRecorder ? EngineRecorder() : nil)
        self.mic = mic ?? EngineMicCapture(buffer: EngineCaptureBuffer(), raw: self.recorder?.raw)
        self.device = device ?? SystemDeviceConditions()
        self.isBuiltIn = isBuiltIn
        self.inFlightAllowed = inFlightAllowed
        scratch = [Float](repeating: 0, count: self.mic.buffer.capacity)
        monitoringSince = self.device.now
        lastSave = self.device.now
        assert(scratch.count >= PowerplantDSP.hopLength)
    }

    // MARK: - Pilot actions

    /// Try the microphone now, and not once a minute after `maxMicStarts` that failed: the pilot did something, or
    /// answered the permission question.
    func retryMicrophone() {
        micStarts = 0
        monitoringSince = device.now
        tick()
        assert(!isForgotten)
    }

    /// The pilot has done nothing for longer than a run-up takes. Then the battery counts again (`ListenerPowerPolicy`), and the device
    /// may lock itself. That closes the microphone.
    private var isForgotten: Bool { device.now.timeIntervalSince(monitoringSince) >= ListenerPowerPolicy.runUpSeconds }

    /// Open the run-up mag check for this aircraft. Returns false when it cannot run (feature not
    /// built in, or no valid powerplant on the profile).
    @discardableResult
    func beginMagCheck(_ a: AircraftProfile) -> Bool {
        guard isBuiltIn, let spec = a.powerplant, spec.isValid else { return false }
        magAircraft = a
        clearMagCheck()
        mic.askPermission(for: self)
        retryMicrophone()
        assert(magAircraft != nil)
        return true
    }

    func endMagCheck() {
        guard magAircraft != nil else { return }
        magAircraft = nil
        tick()
        assert(magAircraft == nil)
    }

    /// Start the mag check over: a new run-up, or the other engine of a twin.
    func resetMagCheck() {
        guard magAircraft != nil else { return }
        recorder?.startedOver()
        clearMagCheck()
        retryMicrophone()       // it was off while the result was showing
    }

    /// A mag check is open. After it, its last readings stay here until the next one.
    var isCheckingMags: Bool { magAircraft != nil }

    /// Each mag has to wait until BOTH is read, and nothing can be selected once the result shows.
    func canSelectMag(_ p: MagCheckAssist.Position) -> Bool { magAircraft != nil && magAssist.canSelect(p) }

    /// What BOTH read before the last mag, whole RPM, while BOTH is being read again.
    var magLastBoth: Int? { magAssist.lastBoth.isFinite ? Int(magAssist.lastBoth.rounded()) : nil }

    /// The pilot tapped a switch position: read it from sound heard after this moment.
    func selectMag(_ p: MagCheckAssist.Position) {
        guard magAircraft != nil else { return }
        let counts = magAssist.select(p)
        if counts { forgetSound() }
        recorder?.tapped(p, mic.buffer.passed)
        guard counts else { return }
        magRestart = nil
        if mic.isRunning { monitoringSince = device.now } else { retryMicrophone() }        // the pilot is there, and goes on
        publishMagReadings()
        assert(!magHeld && magSummary == nil)
    }

    /// Compare the three positions and end the run: the microphone closes, and only `resetMagCheck` begins
    /// another. Does nothing before the run is complete.
    private func finishMagCheck() {
        guard magAssist.isComplete else { return }
        magSummary = magAssist.summary()
        magComb = magAssist.comb()
        if let magSummary { recorder?.got(magSummary, magComb) }
        magAssist.finish()
        publishMagReadings()
        assert(magSummary != nil && magComb != nil)
    }

    /// The engine-sound screen opened for this aircraft. Listening is continuous while it is open,
    /// on the ground too: the pilot asked to see the sound. Returns false when it cannot run.
    @discardableResult
    func beginWatching(_ a: AircraftProfile) -> Bool {
        guard isBuiltIn, let spec = a.powerplant, spec.isValid else { return false }
        watchAircraft = a
        mic.askPermission(for: self)
        retryMicrophone()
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
        snoozedUntil = device.now.addingTimeInterval(EngineListener.snoozeSeconds)
        alert = nil
        assert(snoozedUntil > device.now)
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
        retryMicrophone()
        assert(foreground || !mic.isRunning, "the microphone is never open in the background")
    }

    /// The app is going away: save and release the microphone.
    func shutdown() {
        saveBaseline()
        stopMic("the app was closed", isProblem: false)
        device.keepScreenOn(false)
        schedule(0)
        status = .off
        assert(!mic.isRunning && timer == nil)
    }

    // MARK: - Tick

    /// In-flight listening is on: this build has it, and the pilot has switched it on.
    private var inFlightOn: Bool { inFlightAllowed && inFlightEnabled }

    /// Re-evaluate everything. Called by the timer and on any pilot action.
    func tick() {
        guard isBuiltIn else { status = .off; return }
        let target = magAircraft ?? watchAircraft ?? (inFlightOn ? context?.engineListenerAircraft : nil)
        guard let target, let spec = target.powerplant, spec.isValid else { stand(down: .off); return }
        choose(target, spec: spec)
        guard foreground else { stand(down: .waiting); return }
        if context?.engineListenerMicBusy == true {
            stand(down: .unavailable("The microphone is in use. Stop live transcription to use this."))
            return
        }
        let inputs = policyInputs()
        recorder?.device(inputs)
        switch ListenerPowerPolicy.decide(inputs) {
        case .listen: listen()
        case .idle: stand(down: .waiting)
        case .paused(let why): stand(down: .paused(why))
        }
        if device.now.timeIntervalSince(lastSave) > EngineListener.saveEvery { saveBaseline() }
        assert(pipeline != nil)
    }

    private func policyInputs() -> ListenerPowerPolicy.Inputs {
        var i = device.powerInputs()
        i.airborne = inFlightOn && context?.engineListenerAirborne == true      // or a result left showing opens it
        i.runUpOpen = magAircraft != nil ? magSummary == nil : watchAircraft != nil && recorder?.run != nil
        i.soundOpen = watchAircraft != nil
        i.suspicious = pipeline?.monitor.anyFlagged ?? false
        i.elapsed = device.now.timeIntervalSince(monitoringSince)
        assert(i.batteryLevel <= 1)
        return i
    }

    /// Switch pipelines when the aircraft (or its powerplant) changes, saving the old baseline.
    private func choose(_ a: AircraftProfile, spec: PowerplantSpec) {
        let forMag = magAircraft != nil
        if let current = aircraft, current.id == a.id, current.powerplant == spec, pipeline != nil,
           pipelineForMag == forMag { return }
        saveBaseline()
        stopMic("another screen or aircraft", isProblem: false)
        aircraft = a
        pipelineForMag = forMag
        let learnt = forMag || !inFlightAllowed ? PowerplantBaseline() : store.load(aircraft: a.id, spec: spec)
        pipeline = EngineSoundPipeline(spec: spec, baseline: learnt)
        display.reset()
        displayRevision &+= 1
        monitoringSince = device.now
        alert = nil
        normalRun = 0
        assert(pipeline != nil, "spec was validated by the caller")
    }

    private func listen() {
        if mic.isRunning && silentTicks >= EngineListener.maxSilentTicks {
            micProblem = EngineListener.micSilent
            stand(down: .unavailable(micProblem + " Trying again."))
            return
        }
        if !mic.isRunning {
            let sinceLast = device.now.timeIntervalSince(lastMicStart)
            guard micStarts < EngineListener.maxMicStarts || sinceLast >= EngineListener.micRetrySeconds else {
                stand(down: .unavailable(micProblem + " Trying again once a minute."))
                return
            }
            micStarts = min(micStarts + 1, EngineListener.maxMicStarts)
            lastMicStart = device.now
            windowsSinceStart = 0
            stopMic("the microphone stopped by itself", isProblem: true)     // if it did, clean up after it first
            let problem = mic.start()
            micProblem = problem ?? EngineListener.micStopped       // an older reason is no longer the reason
            if let problem { stand(down: .unavailable(problem)); return }
            beginRecording()
        }
        device.keepScreenOn((magAircraft != nil || watchAircraft != nil) && !isForgotten)       // a screen is open that shows what is heard
        status = .listening
        schedule(EngineListener.activeTick)
        drainAndAnalyse()
        assert(silentTicks <= EngineListener.maxSilentTicks)
    }

    private func stand(down s: Status) {
        assert(s != .listening)
        let isProblem = s != .off && s != .waiting
        stopMic(whyItStops(s), isProblem: isProblem)
        // The pilot reads the result with both hands full, and the microphone is off by then.
        let isResult = s == .waiting && foreground && magAircraft != nil && magSummary != nil
        device.keepScreenOn(isResult && !isForgotten)
        if isProblem && s != status { recorder?.missed(whyItStops(s), aircraft) }
        status = s
        // Off still ticks slowly while in-flight monitoring is on: the pilot may file a flight later.
        schedule(s == .off && !inFlightOn ? 0 : EngineListener.quietTick)
        if s == .off { saveBaseline(); aircraft = nil; pipeline = nil; recorder?.run = nil }
        assert(!mic.isRunning)
    }

    /// The last line of a recording's log.
    private func whyItStops(_ s: Status) -> String {
        assert(s != .listening)
        if case .unavailable(let problem) = s { return problem }
        if case .paused(let why) = s { return "the listener paused: \(why.words)" }  // p10: alloc-ok built only when a recording ends
        if !foreground { return "the app left the screen" }
        return magAircraft != nil && magSummary != nil ? "the mag check is complete" : "the screen was closed"
    }

    private func stopMic(_ why: @autoclosure () -> String, isProblem: Bool) {
        mic.stop(releasingSession: context?.engineListenerMicBusy != true)
        silentTicks = 0
        forgetSound()
        interruptMagCheck()
        recorder?.end(why(), isProblem: isProblem)
        publishRecording()
        assert(!mic.isRunning && !magHeld)
    }

    /// The microphone just started. Does nothing outside a test run (`EngineRecorder.isOn`).
    private func beginRecording() {
        guard let recorder, let a = aircraft, let spec = a.powerplant, mic.isRunning, mic.rawRate > 0 else { return }
        let kind = magAircraft != nil && magSummary == nil ? EngineRecording.Kind.magCheck : .sound     // the result can stay open under the sound
        recorder.begin(kind: kind, a, spec, rate: mic.rawRate, microphone: mic.details, passed: mic.buffer.passed)
        if kind == .magCheck, let p = magAssist.position { recorder.tapped(p, mic.buffer.passed) }      // before there was any sound
        publishRecording()
        assert(recorder.isRecording || recorder.problem != nil || !recorder.isOn)
    }

    private func publishRecording() {
        guard let recorder else { return }
        if recordedSeconds != recorder.seconds { recordedSeconds = recorder.seconds }
        if recordedSound != recorder.sound { recordedSound = recorder.sound }
        if recorderProblem != recorder.problem { recorderProblem = recorder.problem }
        assert(recordedSeconds == nil || recorder.isRecording)
    }

    /// Sound was lost. A mag check with both mags read ends with its result; one that has less starts over.
    private func interruptMagCheck() {
        if magAssist.interrupt() {
            magRestart = .interrupted
            publishMagReadings()
        }
        finishMagCheck()
        assert(!magHeld)
    }

    /// What comes next must not be mixed with what was heard so far, nor shown beside it.
    private func forgetSound() {
        mic.buffer.reset()
        pipeline?.resetAudio()
        guard latest != nil else { return }     // nothing heard since the last time
        latest = nil
        assessment = nil
        display.reset()
        displayRevision &+= 1
        assert(!display.hasLock)
    }

    private func schedule(_ interval: TimeInterval) {
        assert(interval >= 0)
        guard interval != tickInterval else { return }
        timer?.invalidate()
        timer = nil
        tickInterval = interval
        guard interval > 0 else { return }
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = interval * 0.2           // let iOS coalesce wake-ups
        RunLoop.main.add(t, forMode: .common)  // the default mode stops while a finger scrolls the sheet
        timer = t
    }

    // MARK: - Analysis

    /// Where this window's RPM can be (see the type's comment).
    private func search() -> RPMSearch {
        guard magAircraft != nil else { return watchAircraft != nil ? .anywhere : .nearLast }
        guard magAssist.position != nil, let spec = aircraft?.powerplant else { return .anywhere }
        return .within(magAssist.searchBand(redline: Double(spec.rpmMax)))
    }

    private func drainAndAnalyse() {
        guard let pipeline else { return }
        let inMag = magAircraft != nil
        // Learn only in flight: a ground run-up, or the screen opened on the ramp, sounds different.
        let learn = inFlightAllowed && !inMag && (context?.engineListenerAirborne ?? false)
        let (n, clipped, overflowed, isSilent) = scratch.withUnsafeMutableBufferPointer { mic.buffer.drain(into: $0) }
        recorder?.keepUp(mic.buffer.passed, clipped: clipped)
        publishRecording()
        if overflowed { pipeline.resetAudio(); interruptMagCheck() }     // the app did not run for seconds
        silentTicks = isSilent ? silentTicks + 1 : 0
        guard n > 0 else { return }
        let out = scratch.withUnsafeBufferPointer {
            pipeline.feed(UnsafeBufferPointer(rebasing: $0[0..<n]), clipped: clipped, learn: learn, search: search())
        }
        guard let out else { recorder?.ticked(); return }
        let (r, a) = out
        recorder?.heard(r)
        if !isSilent { windowsSinceStart = min(windowsSinceStart + 1, MagCheckAssist.steadyWindows) }
        if windowsSinceStart == MagCheckAssist.steadyWindows { micStarts = 0 }      // one that stops sooner is no use
        micProblem = EngineListener.micStopped
        latest = r
        assessment = a
        pipeline.analyzer.render(into: display, result: r, baseline: pipeline.monitor.baseline)
        displayRevision &+= 1
        if inMag {
            magAssist.record(r, lowest: MagCheckAssist.runUpShare.lowerBound * pipeline.analyzer.orders.rpmMax, frame: display)
            publishMagReadings()
            recorder?.shows(magAssist, restart: magRestart)
            finishMagCheck()
        } else {
            if learn { judge(a, r) }     // no in-flight alert from a screen opened on the ground
            baselineWindows = pipeline.monitor.baseline.windows(near: r.rpm)
        }
    }

    private func judge(_ a: EngineSoundAssessment, _ r: EngineWindowResult) {
        assert(inFlightAllowed)
        guard let id = aircraft?.id else { return }
        switch a {
        case .differsFromBaseline(let z):
            normalRun = 0
            guard device.now >= snoozedUntil else { return }
            if alert == nil { alert = EngineSoundAlert(aircraftID: id, z: z, rpm: r.rpm) }
        case .normal:
            normalRun += 1
            if normalRun >= EngineListener.clearAfterNormalWindows { alert = nil }
        case .noAssessment:
            break
        }
        assert(normalRun >= 0)
    }

    private func clearMagCheck() {
        magAssist = MagCheckAssist(magAircraft?.powerplant ?? PowerplantSpec())
        magSummary = nil
        magComb = nil
        magRestart = nil
        recorder?.forgetResult()
        publishMagReadings()
        assert(!magHeld && !magAssist.isReady)
    }

    /// Per window: publish only what changed.
    private func publishMagReadings() {
        assert(magRPM.count == MagCheckAssist.Position.right.rawValue + 1)
        if magPosition != magAssist.position { magPosition = magAssist.position }
        if let loss = magAssist.loss, magRestart == nil { magRestart = loss == .fellFar ? .fellFar : loss == .notHeard ? .notHeard : .rpmChanged }
        for i in 0...MagCheckAssist.Position.right.rawValue {
            guard let p = MagCheckAssist.Position(rawValue: i) else { continue }
            let v = magAssist.rpm(p)
            let whole = v.isFinite ? Int(v.rounded()) : nil
            if magRPM[i] != whole { magRPM[i] = whole }  // p10: alloc-ok @Published copies three values, only when a shown RPM changes
        }
        if magHeld != magAssist.isRead { magHeld = magAssist.isRead }
        if magWait != magAssist.wait { magWait = magAssist.wait }
        if magAgain != magAssist.thrownOut { magAgain = magAssist.thrownOut }
        if magUnfinished != magAssist.unfinished { magUnfinished = magAssist.unfinished }
        if magMayHaveQuit != magAssist.mayHaveQuit { magMayHaveQuit = magAssist.mayHaveQuit }
        if isEngineUnheard != magAssist.isUnheard { isEngineUnheard = magAssist.isUnheard }
        if isMagOverdue != magAssist.isOverdue { isMagOverdue = magAssist.isOverdue }
    }

    private func saveBaseline() {
        lastSave = device.now
        guard inFlightAllowed, !pipelineForMag, let a = aircraft, let spec = a.powerplant, let p = pipeline else { return }
        store.save(p.monitor.baseline, aircraft: a.id, spec: spec)
    }
}
