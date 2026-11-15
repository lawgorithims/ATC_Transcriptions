import AVFoundation
import Accelerate

/// The microphone side of the engine listener: the built-in mic, through AVAudioEngine, resampled
/// to 4 kHz mono and written to an `EngineCaptureBuffer`. Separate from `DeviceAudioSource` (the
/// transcription capture) because it differs on every setting that matters here:
///  - **No Bluetooth HFP.** A headset mic hears the pilot's voice through a noise-cancelling
///    boom, not the engine. The session is configured without `.allowBluetoothHFP`, and any input
///    route other than the built-in mic is refused with a reason.
///  - **`.measurement` mode**, so iOS applies no AGC, high-pass or voice processing. A high-pass
///    would remove the low orders this listener measures.
///  - **4 kHz out, 0.1 s IO buffer.** The analysis stops at 1 kHz, so 4 kHz loses nothing. The
///    long IO buffer wakes the CPU about 10 times a second instead of about 100.
///
/// Restart after an interruption (a call, Siri) is the listener's job: it sees `isRunning` go
/// false on its next tick and calls `start()` again, with a bounded retry count. No notification
/// observers or stored callbacks live here.
///
/// CODING STANDARD: Power of Ten. The converter output buffer is allocated once per `start()`, not
/// per tap callback. Every AVAudioSession and AVAudioEngine result is checked; failures come back as
/// a pilot-readable reason. Known exception, documented rather than hidden: AVAudioConverter's
/// input block is a closure created per tap callback (about 10 per second); Apple offers no
/// closure-free resampling API with filter state.
final class EngineMicCapture {
    static let ioBufferSeconds = 0.1
    /// A raw sample at or above this magnitude counts as full scale.
    static let clipLevel: Float = 0.999
    /// Converter output frames per tap callback: 1 s of 4 kHz, far above the 0.1 s we expect.
    static let outCapacity: AVAudioFrameCount = 4_000

    let buffer: EngineCaptureBuffer
    private var engine: AVAudioEngine?

    init(buffer: EngineCaptureBuffer) { self.buffer = buffer }

    var isRunning: Bool { engine?.isRunning ?? false }

    /// Start listening. Returns nil on success, or why it could not start (for the pilot to read).
    func start() -> String? {
        stop()
        if let problem = Self.configureSession() { return problem }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: PowerplantDSP.sampleRate,
                                            channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat),
              let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: Self.outCapacity) else {
            Self.releaseSession()
            return "No microphone input is available."
        }
        let sink = buffer
        let tapFrames = AVAudioFrameCount(inFormat.sampleRate * Self.ioBufferSeconds)
        input.installTap(onBus: 0, bufferSize: tapFrames, format: inFormat) { raw, _ in
            Self.process(raw, converter: converter, out: out, sink: sink)
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            Self.releaseSession()
            return "The microphone did not start."
        }
        self.engine = engine
        assert(engine.isRunning)
        return nil
    }

    /// Stop and release the audio session so other apps' audio resumes. Safe to call when stopped.
    func stop() {
        guard let e = engine else { return }
        e.inputNode.removeTap(onBus: 0)
        if e.isRunning { e.stop() }
        engine = nil
        Self.releaseSession()
        assert(engine == nil)
    }

    // MARK: - Audio thread

    private static func process(_ raw: AVAudioPCMBuffer, converter: AVAudioConverter,
                                out: AVAudioPCMBuffer, sink: EngineCaptureBuffer) {
        guard let ch = raw.floatChannelData, raw.frameLength > 0 else { return }
        var peak: Float = 0
        vDSP_maxmgv(ch[0], 1, &peak, vDSP_Length(raw.frameLength))
        out.frameLength = 0
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, state in
            if fed { state.pointee = .noDataNow; return nil }
            fed = true
            state.pointee = .haveData
            return raw
        }
        guard status != .error, let o = out.floatChannelData, out.frameLength > 0 else { return }
        assert(out.frameLength <= outCapacity)
        sink.write(UnsafeBufferPointer(start: o[0], count: Int(out.frameLength)), clipped: peak >= clipLevel)
    }

    // MARK: - Session

    private static func configureSession() -> String? {
        let session = AVAudioSession.sharedInstance()
        guard AVAudioApplication.shared.recordPermission == .granted else {
            return "Microphone access is off. Allow it in Settings, Obelisk, Microphone."
        }
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            return "The audio session could not start."
        }
        if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            if (try? session.setPreferredInput(mic)) == nil { releaseSession(); return "The built-in microphone could not be selected." }
        }
        // Preferences, not requirements: the hardware may ignore them, and the analysis copes.
        _ = try? session.setPreferredIOBufferDuration(ioBufferSeconds)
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
