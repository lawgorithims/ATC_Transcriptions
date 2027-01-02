import Foundation

/// Fixed-capacity FIFO of Float samples. Storage allocated once at init (Power of Ten rule 3);
/// writing past capacity overwrites the oldest samples.
struct SampleRing {
    let capacity: Int
    private var storage: [Float]
    private var head = 0
    private(set) var count = 0

    init(capacity: Int) {
        precondition(capacity > 0, "SampleRing capacity must be positive")
        self.capacity = capacity
        storage = [Float](repeating: 0, count: capacity)
    }

    mutating func write(_ src: UnsafeBufferPointer<Float>) {
        let n = src.count
        guard n > 0 else { return }
        let start = n > capacity ? n - capacity : 0      // only the newest `capacity` samples matter
        for i in start..<n {
            storage[head] = src[i]
            head += 1
            if head == capacity { head = 0 }
        }
        count = min(capacity, count + (n - start))
        assert(head >= 0 && head < capacity)
    }

    /// Copy the newest `dst.count` samples, oldest first. False when fewer are buffered.
    func copyNewest(into dst: UnsafeMutableBufferPointer<Float>) -> Bool {
        let n = dst.count
        guard n > 0, n <= count else { return false }
        var idx = head - n
        if idx < 0 { idx += capacity }
        for i in 0..<n {
            dst[i] = storage[idx]
            idx += 1
            if idx == capacity { idx = 0 }
        }
        assert(idx >= 0 && idx < capacity)
        return true
    }

    mutating func reset() { head = 0; count = 0 }
}

/// What the newest window is worth, for the screens and for a mag check.
enum EngineWindowState: Equatable {
    case heard
    /// No engine in the sound, or too little of it.
    case notFound, faint
    /// The throttle moves.
    case changing
    /// The microphone was overdriven.
    case tooLoud

    /// Of a window's RPM: 5 dB between its lines and the gaps.
    static let minConfidence = 0.5
    static let maxSlewRPMPerS = 30.0
}

/// 4 kHz samples in, one window per 0.5 s hop out, for a screen that is open: the mag check, or the sound itself. Listening in flight has
/// its own analysis (`EngineFlightWatch`). The capture side (AVAudioEngine tap + converter to 4 kHz) only calls `feed`.
///
/// CODING STANDARD: Power of Ten. `feed` handles any chunk size but analyses one window per call, the
/// newest: a burst after a stall cannot run unbounded work, and no window is analysed twice. Hops that
/// came in late are skipped.
final class EngineSoundPipeline {
    static let hopSeconds = Double(PowerplantDSP.hopLength) / PowerplantDSP.sampleRate

    let analyzer: EngineAnalyzer
    /// Of the window before; NaN after a gap in the sound.
    private var lastRPM = Double.nan
    private var ring = SampleRing(capacity: PowerplantDSP.windowLength * 2)
    private var window = [Float](repeating: 0, count: PowerplantDSP.windowLength)
    private var sinceHop = 0
    /// Samples since the last chunk with clipped sound in it, counted up to a window's length: with fewer, the
    /// newest window still holds some of that chunk.
    private var sinceClip = PowerplantDSP.windowLength

    init?(spec: PowerplantSpec) {
        guard let a = EngineAnalyzer(spec: spec) else { return nil }
        analyzer = a
        assert(ring.capacity >= PowerplantDSP.windowLength)
        assert(window.count == PowerplantDSP.windowLength)
    }

    /// Feed resampled 4 kHz audio. `clipped` = the raw input chunk hit full scale.
    /// Returns the newest window and what it is worth, or nil when no hop completed.
    func feed(_ samples: UnsafeBufferPointer<Float>, clipped: Bool, search: RPMSearch = .nearLast) -> (EngineWindowResult, EngineWindowState)? {
        ring.write(samples)
        sinceHop += samples.count
        sinceClip = clipped ? 0 : min(sinceClip + samples.count, PowerplantDSP.windowLength)
        let isClipped = sinceClip < PowerplantDSP.windowLength
        guard sinceHop >= PowerplantDSP.hopLength else { return nil }
        sinceHop -= PowerplantDSP.hopLength
        if sinceHop >= PowerplantDSP.hopLength { sinceHop = 0 }
        assert(sinceHop >= 0 && sinceHop < PowerplantDSP.hopLength)
        guard ring.count >= PowerplantDSP.windowLength else { return nil }
        return analyzeNewest(clipped: isClipped, search: search)
    }

    private func analyzeNewest(clipped: Bool, search: RPMSearch) -> (EngineWindowResult, EngineWindowState)? {
        let ok = window.withUnsafeMutableBufferPointer { ring.copyNewest(into: $0) }
        guard ok else { return nil }
        var previous = Double.nan
        var band: ClosedRange<Double>?
        switch search {
        case .nearLast: previous = lastRPM
        case .anywhere: break
        case .within(let range): band = range
        }
        let r = window.withUnsafeBufferPointer {
            analyzer.analyze($0, previousRPM: previous, band: band, clipped: clipped)
        }
        let state = worth(r)
        lastRPM = r.rpm.isFinite ? r.rpm : .nan
        return (r, state)
    }

    private func worth(_ r: EngineWindowResult) -> EngineWindowState {
        let slew = lastRPM.isFinite && r.rpm.isFinite ? abs(r.rpm - lastRPM) / EngineSoundPipeline.hopSeconds : 0
        assert(slew >= 0)
        if !r.isMeasured { return .notFound }
        if r.clipped { return .tooLoud }
        if r.confidence < EngineWindowState.minConfidence { return .faint }
        return slew > EngineWindowState.maxSlewRPMPerS ? .changing : .heard
    }

    /// Forget buffered sound: old samples spliced to new ones would fake a jump. The old RPM no longer bounds the search either.
    func resetAudio() {
        ring.reset()
        sinceHop = 0
        sinceClip = PowerplantDSP.windowLength
        lastRPM = .nan
    }
}
