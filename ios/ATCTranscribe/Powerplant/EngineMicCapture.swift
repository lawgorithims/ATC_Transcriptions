import AVFoundation

/// The microphone side of the engine listener: the built-in mic, through AVAudioEngine, resampled
/// to 4 kHz mono and written to an `EngineCaptureBuffer`. Separate from `DeviceAudioSource` (the
/// transcription capture) because it differs on every setting that matters here:
///  - **No Bluetooth HFP.** A headset mic hears the pilot's voice through a noise-cancelling
///    boom, not the engine. The session is configured without `.allowBluetoothHFP`, and any input
///    route other than the built-in mic is refused with a reason.
///  - **`.measurement` mode**, which asks iOS for as little processing as possible. A high-pass
///    would remove the low orders this listener measures. Apple does not promise a fixed gain.
///  - **4 kHz out, 0.1 s IO buffer.** The analysis stops at 1 kHz, so 4 kHz loses nothing. The
///    long IO buffer wakes the CPU about 10 times a second instead of about 100.
///
/// Restart after an interruption (a call, Siri) is the listener's job: it sees `isRunning` go
/// false on its next tick and calls `start()` again, at a bounded rate. No notification observers or
/// stored callbacks live here.
///
/// CODING STANDARD: Power of Ten. What happens to each block of sound is in `EngineIntake`. Every AVAudioSession
/// and AVAudioEngine result is checked; failures come back as a pilot-readable reason.
final class EngineMicCapture: EngineMicrophone {
    static let ioBufferSeconds = 0.1

    let buffer: EngineCaptureBuffer
    let raw: EngineRawBuffer?
    private(set) var rawRate = 0
    private var engine: AVAudioEngine?
    /// The session is active for this microphone, running or not.
    private var holdsSession = false

    init(buffer: EngineCaptureBuffer, raw: EngineRawBuffer? = nil) { self.buffer = buffer; self.raw = raw }

    var isRunning: Bool { engine?.isRunning ?? false }

    /// iOS ends an app that asks without a purpose string in its Info.plist, so only a build with a
    /// microphone feature may ask, and only if the string really is there.
    func askPermission(for listener: EngineListener) {
        guard Features.microphoneCompiledIn,
              Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else { return }
        guard AVAudioApplication.shared.recordPermission == .undetermined else { return }
        AVAudioApplication.requestRecordPermission { [weak listener] _ in Task { @MainActor in listener?.retryMicrophone() } }
    }

    /// Start listening. Returns nil on success, or why it could not start (for the pilot to read).
    func start() -> String? {
        stop(releasingSession: false)       // configured again right below
        if let problem = Self.configureSession() { holdsSession = false; return problem }
        holdsSession = true
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard let intake = EngineIntake(from: inFormat, to: buffer, keeping: raw) else {
            release()
            return "No microphone input is available."
        }
        rawRate = Int(inFormat.sampleRate.rounded())
        let tapFrames = AVAudioFrameCount(inFormat.sampleRate * Self.ioBufferSeconds)
        input.installTap(onBus: 0, bufferSize: tapFrames, format: inFormat) { intake.take($0, at: $1) }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            release()
            return "The microphone did not start."
        }
        self.engine = engine        // a route change may have stopped it already: `isRunning` tells the listener
        return nil
    }

    /// Stop, and release the audio session so other apps' audio resumes. Safe to call when stopped.
    func stop(releasingSession: Bool) {
        if let e = engine {
            e.inputNode.removeTap(onBus: 0)
            if e.isRunning { e.stop() }
            engine = nil
        }
        if releasingSession { release() }
        assert(engine == nil)
    }

    private func release() {
        guard holdsSession else { return }
        holdsSession = false
        Self.releaseSession()
        assert(engine == nil)
    }

    /// For a recording: iPads and iPhones have several microphones, and iOS chooses.
    var details: [String: String] {
        let session = AVAudioSession.sharedInstance(), port = session.currentRoute.inputs.first
        assert(rawRate >= 0)
        return ["port": port?.portName ?? "", "source": port?.selectedDataSource?.dataSourceName ?? "",
                "pattern": port?.selectedDataSource?.selectedPolarPattern?.rawValue ?? "",
                "channels": String(engine?.inputNode.outputFormat(forBus: 0).channelCount ?? 0),  // p10: alloc-ok once per recording
                "gain": session.isInputGainSettable ? String(session.inputGain) : "fixed",  // p10: alloc-ok once per recording
                "block": String(session.ioBufferDuration), "mode": session.mode.rawValue,  // p10: alloc-ok once per recording
                "output": session.currentRoute.outputs.first?.portType.rawValue ?? "",
                "other sound": String(session.isOtherAudioPlaying), "muted": String(AVAudioApplication.shared.isInputMuted)]  // p10: alloc-ok once per recording
    }

    // MARK: - Session

    private static func configureSession() -> String? {
        let session = AVAudioSession.sharedInstance()
        switch AVAudioApplication.shared.recordPermission {
        case .granted: break
        case .undetermined: return "Allow the microphone to start."         // the question is on the screen
        default: return "Microphone access is off. Allow it in this device's Settings app: Privacy & Security, Microphone."
        }
        do {
            // Other sound keeps playing where it was: in the pilot's Bluetooth headset (A2DP is output only,
            // so its microphone stays out of it), or on the speaker and not in an iPhone's earpiece.
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
            try session.setActive(true)
        } catch {
            return "The audio session could not start."
        }
        if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            if (try? session.setPreferredInput(mic)) == nil { releaseSession(); return "The built-in microphone could not be selected." }
        }
        // Preferences, not requirements: the hardware may ignore them, and the analysis copes.
        _ = try? session.setPreferredIOBufferDuration(ioBufferSeconds)
        _ = try? session.setPrefersNoInterruptionsFromSystemAlerts(true)        // a call that only rings
        guard session.currentRoute.inputs.first?.portType == .builtInMic else {
            releaseSession()
            return "Engine listening uses the device's own microphone. Unplug or disconnect the headset input."
        }
        return nil
    }

    private static func releaseSession() {
        // Can fail while another client still holds the session; there is nothing further to do.
        _ = try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
