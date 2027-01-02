import Foundation

/// What the listener needs from the rest of the app, read on each tick. A protocol rather than
/// stored closures (Power of Ten rule 9); `AppModel` conforms.
@MainActor
protocol EngineListenerContext: AnyObject {
    /// Speed, altitude and height, as far as they are known now.
    var engineListenerConditions: FlightConditions { get }
    /// The filed aircraft, whether it can be listened to or not.
    var engineListenerFiled: AircraftProfile? { get }
    /// The only aircraft in the hangar that can be listened to. It counts when none is filed.
    var engineListenerOnly: AircraftProfile? { get }
    /// Another feature (live transcription) holds the microphone.
    var engineListenerMicBusy: Bool { get }
}

extension EngineListenerContext {
    var engineListenerOnly: AircraftProfile? { nil }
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
    /// Also called for a microphone that stopped by itself, or that is off already: it still holds the audio session. Keep the
    /// session when another feature is using it: releasing it would stop that feature's sound too. And between two looks in
    /// flight: other sound would change each time.
    func stop(releasingSession: Bool)
}

/// The clock and the state of the device, read on each tick. `SystemDeviceConditions` is the only one in
/// the app; tests use one whose clock they move themselves.
@MainActor
protocol DeviceConditions: AnyObject {
    /// Never jumps, so only the time between two readings means anything.
    var now: Date { get }
    /// The time of day, for what the pilot reads.
    var date: Date { get }
    /// Battery, heat and Low Power Mode. The listener fills in the rest.
    func powerInputs() -> ListenerPowerPolicy.Inputs
    /// The device must not lock itself: that ends the listening.
    func keepScreenOn(_ on: Bool)
    /// In the device's own axes, in g: which way is down. nil when the device cannot say.
    func acceleration() -> SIMD3<Double>?
    /// Nobody asks for that any more.
    func stopSensing()
    /// The pilot does not see the screen, so what is on it has to be spoken.
    var isVoiceOverOn: Bool { get }
}

extension DeviceConditions {
    var date: Date { Date() }
    func acceleration() -> SIMD3<Double>? { nil }
    func stopSensing() {}
    var isVoiceOverOn: Bool { false }
}

/// Runs the engine listener: owns the microphone, the screens' analysis, the mag check, listening in flight and the battery
/// policy. Three modes:
///  - **Mag check** while the run-up sheet is open: continuous, and RPM is searched only where the
///    selected switch position can put it.
///  - **Sound screen** while it is open: continuous, and RPM is searched from idle to redline in every
///    window, because the pilot may be moving the throttle.
///  - **In flight** when the pilot has switched it on: a look of 8 seconds whenever `flight` wants one, and the microphone is off
///    between them. A screen can be open meanwhile, and both hear the same sound.
///    Only in a build where `Features.engineInFlightListening` is on.
///
/// Driven by one timer: every 0.5 s while the microphone is open, every 5 s while it waits to open it or for a flight, off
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
        /// Microphone off between looks, or nothing to listen to right now.
        case waiting
        case paused(ListenerPowerPolicy.PauseReason)
        case unavailable(String)
    }

    static let activeTick: TimeInterval = 0.5
    static let quietTick: TimeInterval = 5
    static let maxMicStarts = 20
    static let micRetrySeconds: TimeInterval = 60
    static let maxSilentTicks = 8           // 4 s
    /// A microphone that brought this much sound works: 3.5 s, enough for a mag reading.
    static let enoughSound = PowerplantDSP.windowLength + (MagCheckAssist.steadyWindows - 1) * PowerplantDSP.hopLength

    @Published private(set) var status: Status = .off
    @Published private(set) var latest: EngineWindowResult?
    /// What that window is worth.
    @Published private(set) var windowState: EngineWindowState?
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
    /// Listening in flight. Views observe it by itself: this class publishes twice a second.
    let flight: EngineFlightMonitor
    /// The sound for a notice in flight. A test listens here instead.
    var signal: @MainActor (EngineMoment, PowerplantSpec) -> Void = { EngineSignal.play($0, $1) }

    /// One listener per app, like `EntitlementStore.shared`: the views that read it are presented
    /// from sheets in several places, and a missing environment object is a crash.
    static let shared = EngineListener()

    weak var context: EngineListenerContext?
    private let isBuiltIn: Bool
    private let inFlightAllowed: Bool
    private let mic: EngineMicrophone
    private let device: DeviceConditions
    /// Only in a test build (`Features.engineRecorder`), and it does nothing until the pilot chose it.
    let recorder: EngineRecorder?
    private var scratch: [Float]
    /// For the screen that is open; nil when none is.
    private var pipeline: EngineSoundPipeline?
    private var aircraft: AircraftProfile?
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
    /// Microphone starts since the last one that brought enough sound.
    private var micStarts = 0
    /// Samples since the microphone started, up to `enoughSound`.
    private var soundSinceStart = 0
    private var lastMicStart = Date.distantPast
    private var micProblem = EngineListener.micStopped
    /// Ticks in a row in which a running microphone brought nothing.
    private var silentTicks = 0
    private var foreground = true
    /// A page without the microphone needs the screen: the steps of a test run, which the pilot reads while holding the brakes.
    var isPageOpen = false { didSet { keepScreenOn(false) } }
    /// What the screen was told last.
    private var keepsScreenOn = false

    private static let micStopped = "The microphone keeps stopping."
    private static let micSilent = "No sound is coming from the microphone."

    /// Everything is for tests: the app always takes the defaults, so the microphone and the build's own switches decide.
    init(mic: EngineMicrophone? = nil, device: DeviceConditions? = nil, recorder: EngineRecorder? = nil, flight: EngineFlightMonitor? = nil,
         isBuiltIn: Bool = Features.engineListener, inFlightAllowed: Bool = Features.engineInFlightListening) {
        self.flight = flight ?? EngineFlightMonitor(log: mic == nil && Features.engineRecorder ? EngineFlightLog() : nil)
        self.recorder = recorder ?? (mic == nil && Features.engineRecorder ? EngineRecorder() : nil)
        self.mic = mic ?? EngineMicCapture(buffer: EngineCaptureBuffer(), raw: self.recorder?.raw)
        self.device = device ?? SystemDeviceConditions()
        self.isBuiltIn = isBuiltIn
        self.inFlightAllowed = inFlightAllowed
        scratch = [Float](repeating: 0, count: self.mic.buffer.capacity)
        monitoringSince = self.device.now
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
        forgetRun()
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
        forgetRun()
        tick()
        assert(watchAircraft == nil)
    }

    /// A test run is over when its screen closes, also in flight: what is heard after that must not be recorded.
    private func forgetRun() {
        if magAircraft == nil && watchAircraft == nil { recorder?.run = nil }
        assert(recorder?.run == nil || magAircraft != nil || watchAircraft != nil)
    }

    /// What the pilot wants in flight. The microphone question comes now, and not in the first climb.
    func setFlightMode(_ m: EngineFlightMode) {
        guard flight.mode != m else { return }
        flight.mode = m
        askForMicrophone()
        retryMicrophone()
        assert(flight.mode == m)
    }

    /// The card for listening in flight is on the screen, and listening is on. On a new device iOS may never have asked.
    func askForMicrophone() {
        guard isBuiltIn, inFlightOn else { return }
        mic.askPermission(for: self)
    }

    /// Why it would not listen if a flight began now, apart from the microphone.
    var obstacle: ListenerPowerPolicy.PauseReason? {
        var i = device.powerInputs()
        i.isFlying = true
        i.isLookDue = true
        guard case .paused(let why) = ListenerPowerPolicy.decide(i) else { return nil }
        return why
    }

    /// The listener runs only while the app is in front: an EFB in a flight bag is not listening to
    /// anything useful, and a microphone held in the background is the costliest thing it could do.
    func setForeground(_ active: Bool) {
        guard active != foreground else { return }
        foreground = active
        if !active { flight.keep() }
        retryMicrophone()
        assert(foreground || !mic.isRunning, "the microphone is never open in the background")
    }

    /// Save, and give the microphone back. Nothing in the app calls it: the listener lives as long as the app, and a flight is saved when another app
    /// comes to the front (`setForeground`). The replay tool and the tests need it.
    func shutdown() {
        flight.keep()
        stopMic("the app was closed", isProblem: false)
        mic.stop(releasingSession: context?.engineListenerMicBusy != true)      // in flight the line above keeps the session, and no tick comes any more
        device.stopSensing()
        device.keepScreenOn(false)
        keepsScreenOn = false
        schedule(0)
        status = .off
        assert(!mic.isRunning && timer == nil)
    }

    /// Another part of the app has a sound to play, and iOS plays none while the microphone is open. Listening in flight can wait a few
    /// seconds for it. A screen that is open cannot: then this is false, and the sound has to wait.
    func makeRoom() -> Bool {
        let isNeeded = watchAircraft != nil || (magAircraft != nil && magSummary == nil)
        guard !isNeeded || !mic.isRunning else { return false }
        flight.makeRoom(now: clock)
        mic.stop(releasingSession: context?.engineListenerMicBusy != true)
        tick()
        assert(!mic.isRunning || isNeeded)
        return !mic.isRunning
    }

    // MARK: - Tick

    /// In-flight listening is on: this build has it, and the pilot has switched it on.
    private var inFlightOn: Bool { inFlightAllowed && flight.mode != .off }
    /// Seconds on the clock that never jumps.
    private var clock: Double { device.now.timeIntervalSinceReferenceDate }

    /// Re-evaluate everything. Called by the timer and on any pilot action.
    func tick() {
        guard isBuiltIn else { status = .off; return }
        followFlight()
        turn()
        flight.hears(whyDeaf, now: clock)
        if let notice = flight.signal, !mic.isRunning || magAircraft != nil || watchAircraft != nil {
            // On an engine screen the pilot sees it. iOS plays no sound while the microphone is open, but it speaks.
            if !mic.isRunning || device.isVoiceOverOn, let engine = flight.current?.engine { signal(notice, engine) }
            flight.signaled()
        }
        assert(clock.isFinite)
    }

    /// Why nothing can listen in flight now.
    private var whyDeaf: EngineFlightReport.Gap.Why? {
        guard foreground else { return .hidden }
        if context?.engineListenerMicBusy == true { return .busy }
        switch status {
        case .paused(let why): return why == .hot ? .hot : why == .lowBattery ? .lowBattery : .lowPower
        case .unavailable: return .microphone
        case .off, .listening, .waiting: return nil
        }
    }

    /// The microphone on or off.
    private func turn() {
        let target = magAircraft ?? watchAircraft ?? (flight.isWatching ? flight.aircraft : nil)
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
        // A look is complete: the microphone does not stay open until the next tick.
        if status == .listening && ListenerPowerPolicy.decide(policyInputs()) == .idle { stand(down: .waiting) }
        assert(pipeline != nil || flight.isWatching)
    }

    /// Is there a flight, and what is known about it?
    private func followFlight() {
        guard inFlightOn else {
            if flight.isWatching || flight.banner != nil || flight.isMuted { flight.stop() }     // also what an earlier flight left behind
            device.stopSensing()
            return
        }
        let air = context?.engineListenerConditions ?? FlightConditions()
        flight.follow(context?.engineListenerFiled, only: context?.engineListenerOnly, air,
                      gravity: flight.isWatching ? device.acceleration() : nil, now: clock, date: device.date)
        if !flight.isWatching { device.stopSensing() }
        assert(clock.isFinite)
    }

    private func policyInputs() -> ListenerPowerPolicy.Inputs {
        var i = device.powerInputs()
        i.isFlying = flight.isWatching
        i.isLookDue = flight.isDue(clock)
        i.runUpOpen = magAircraft != nil ? magSummary == nil : watchAircraft != nil && recorder?.run != nil
        i.soundOpen = watchAircraft != nil
        i.elapsed = device.now.timeIntervalSince(monitoringSince)
        assert(i.batteryLevel <= 1)
        return i
    }

    /// Another aircraft, other engine details, or another screen: what was heard for the one before does not count. Only a screen
    /// needs a pipeline.
    private func choose(_ a: AircraftProfile, spec: PowerplantSpec) {
        let forMag = magAircraft != nil, isScreen = forMag || watchAircraft != nil
        if let current = aircraft, current.id == a.id, current.powerplant == spec, (pipeline != nil) == isScreen,
           pipelineForMag == forMag { return }
        stopMic("another screen or aircraft", isProblem: false)
        aircraft = a
        pipelineForMag = forMag
        pipeline = isScreen ? EngineSoundPipeline(spec: spec) : nil
        display.reset()
        displayRevision &+= 1
        monitoringSince = device.now
        assert(pipeline != nil || !isScreen, "spec was validated by the caller")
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
            soundSinceStart = 0
            stopMic("the microphone stopped by itself", isProblem: status == .listening)     // if it did, clean up after it first
            let problem = mic.start()
            micProblem = problem ?? EngineListener.micStopped       // an older reason is no longer the reason
            if let problem { stand(down: .unavailable(problem)); return }
            beginRecording()
        }
        keepScreenOn((magAircraft != nil || watchAircraft != nil) && !isForgotten)       // a screen is open that shows what is heard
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
        keepScreenOn(isResult && !isForgotten)
        if isProblem && s != status { recorder?.missed(whyItStops(s), aircraft) }
        status = s
        schedule(waitingTick(s))
        if s == .off { aircraft = nil; pipeline = nil }
        assert(!mic.isRunning)
    }

    /// In flight the device must not lock itself, or nobody listens, and the list after landing stays empty too. But the screen takes more power
    /// than all of this, so only on a charger: else the pilot's own setting counts, and the card tells of it.
    private func keepScreenOn(_ isNeeded: Bool) {
        let on = foreground && (isNeeded || isPageOpen || (flight.isWatching && device.powerInputs().charging))
        if on != keepsScreenOn { device.keepScreenOn(on) }
        keepsScreenOn = on
        assert(foreground || !on)
    }

    /// Off still ticks slowly while listening in flight is on: that is how a flight is noticed. And a look begins when it is due.
    private func waitingTick(_ s: Status) -> TimeInterval {
        assert(s != .listening)
        guard s == .waiting, magAircraft == nil, watchAircraft == nil, foreground, flight.isWatching else {
            return s == .off && !inFlightOn ? 0 : EngineListener.quietTick
        }
        return min(EngineListener.quietTick, max(EngineListener.activeTick, flight.timeToLook(clock)))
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
        // During a flight the session is kept between two looks.
        let isBetweenLooks = flight.isWatching && foreground && !isProblem && flight.signal == nil
        mic.stop(releasingSession: context?.engineListenerMicBusy != true && !isBetweenLooks)
        silentTicks = 0
        forgetSound()
        interruptMagCheck()
        recorder?.end(why(), isProblem: isProblem)
        publishRecording()
        assert(!mic.isRunning && !magHeld)
    }

    /// The microphone just started. Does nothing outside a test run (`EngineRecorder.isOn`), and never for a look in flight.
    private func beginRecording() {
        guard magAircraft != nil || watchAircraft != nil, let recorder, let a = aircraft, let spec = a.powerplant, mic.isRunning, mic.rawRate > 0 else { return }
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
        flight.startLookOver()
        guard latest != nil else { return }     // nothing heard since the last time
        latest = nil
        windowState = nil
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
        guard magAircraft != nil, magAssist.position != nil, let spec = aircraft?.powerplant else { return .anywhere }
        return .within(magAssist.searchBand(redline: Double(spec.rpmMax)))
    }

    private func drainAndAnalyse() {
        let (n, clipped, overflowed, isSilent) = scratch.withUnsafeMutableBufferPointer { mic.buffer.drain(into: $0) }
        recorder?.keepUp(mic.buffer.passed, clipped: clipped)
        publishRecording()
        if overflowed { pipeline?.resetAudio(); flight.startLookOver(); interruptMagCheck() }     // the app did not run for seconds
        silentTicks = isSilent ? silentTicks + 1 : 0
        guard n > 0 else { return }
        if !isSilent { soundSinceStart = min(soundSinceStart + n, EngineListener.enoughSound) }
        if soundSinceStart == EngineListener.enoughSound { micStarts = 0 }      // one that stops sooner is no use
        scratch.withUnsafeBufferPointer {
            let sound = UnsafeBufferPointer(rebasing: $0[0..<n])
            if flight.isWatching { flight.hear(sound, clipped: clipped, now: clock, date: device.date) }
            analyse(sound, clipped: clipped)
        }
        assert(silentTicks >= 0)
    }

    /// For the screen that is open.
    private func analyse(_ sound: UnsafeBufferPointer<Float>, clipped: Bool) {
        guard let pipeline else { return }
        guard let (r, state) = pipeline.feed(sound, clipped: clipped, search: search()) else { recorder?.ticked(); return }
        recorder?.heard(r)
        latest = r
        windowState = state
        pipeline.analyzer.render(into: display, result: r)
        displayRevision &+= 1
        guard magAircraft != nil else { return }
        magAssist.record(r, lowest: magAssist.runUp.lowerBound * pipeline.analyzer.orders.rpmMax, frame: display)
        publishMagReadings()
        recorder?.shows(magAssist, restart: magRestart)
        finishMagCheck()
        assert(latest != nil)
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
}
