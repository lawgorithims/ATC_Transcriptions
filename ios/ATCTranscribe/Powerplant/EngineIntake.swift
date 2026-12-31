import AVFoundation
import Accelerate

/// What happens to each block of microphone sound, on the audio thread: it is checked for clipping and resampled to
/// the 4 kHz mono that the analysis works with. A build that records also keeps it as it came. Apart from
/// `EngineMicCapture`, so that the tests and the replay tool put sound through the same steps.
///
/// CODING STANDARD: Power of Ten. The output buffer is allocated once, not per block. Known exception, documented
/// rather than hidden: AVAudioConverter's input block is a closure created per block (about 10 per second); Apple
/// offers no closure-free resampling API with filter state.
final class EngineIntake {
    /// A raw sample at or above this magnitude counts as full scale.
    static let clipLevel: Float = 0.999
    /// Converter output frames per block: 2 s of 4 kHz, far above the 0.1 to 0.4 s that a tap can have.
    static let outCapacity: AVAudioFrameCount = 8_000
    /// Half a second of missing sound is a hole. A shorter one spoils a reading or two, and no check has to start over for it.
    static func isHole(_ samples: Int, rate: Double) -> Bool { Double(samples) >= 0.5 * rate }

    private let converter: AVAudioConverter
    private let out: AVAudioPCMBuffer
    private let sink: EngineCaptureBuffer
    private let raw: EngineRawBuffer?
    /// Where the next block has to begin; nil before the first.
    private var next: AVAudioFramePosition?

    /// nil when sound in this format cannot be used.
    init?(from format: AVAudioFormat, to sink: EngineCaptureBuffer, keeping raw: EngineRawBuffer?) {
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32,
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: PowerplantDSP.sampleRate,
                                            channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: outFormat),
              let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: EngineIntake.outCapacity) else { return nil }
        // At the default quality, sound from 3 to 5 kHz folds into the band that is analyzed.
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        // The first channel. For some layouts the converter would choose none, and deliver silence.
        converter.channelMap = [0]
        self.converter = converter
        self.out = out
        self.sink = sink
        self.raw = raw
        assert(out.frameCapacity == EngineIntake.outCapacity)
    }

    /// `when` is the block's place in the sound that the hardware made. It drops blocks when nobody takes them for about
    /// 2 s, and says nothing.
    func take(_ block: AVAudioPCMBuffer, at when: AVAudioTime? = nil) {
        guard let ch = block.floatChannelData, block.frameLength > 0 else { return }
        if let when, when.isSampleTimeValid, when.sampleRate == block.format.sampleRate {
            if let next, when.sampleTime > next {
                let missing = Int(when.sampleTime - next), isHole = EngineIntake.isHole(missing, rate: when.sampleRate)
                raw?.skip(missing, isHole: isHole)
                if isHole { sink.noteHole() }
            }
            next = when.sampleTime + AVAudioFramePosition(block.frameLength)
        }
        var peak: Float = 0
        vDSP_maxmgv(ch[0], 1, &peak, vDSP_Length(block.frameLength))
        raw?.write(UnsafeBufferPointer(start: ch[0], count: Int(block.frameLength)))
        out.frameLength = 0
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, state in
            if fed { state.pointee = .noDataNow; return nil }
            fed = true
            state.pointee = .haveData
            return block
        }
        guard status != .error, let o = out.floatChannelData, out.frameLength > 0 else { return }
        assert(out.frameLength <= EngineIntake.outCapacity)
        sink.write(UnsafeBufferPointer(start: o[0], count: Int(out.frameLength)), clipped: peak >= EngineIntake.clipLevel)
    }
}
