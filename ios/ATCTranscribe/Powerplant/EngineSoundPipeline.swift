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

/// 4 kHz samples in, one assessment per 0.5 s hop out. Owns the analyzer, the monitor and the
/// window buffer; the capture side (AVAudioEngine tap + converter to 4 kHz) only calls `feed`.
///
/// CODING STANDARD: Power of Ten. `feed` handles any chunk size but analyses at most
/// `maxHopsPerFeed` windows per call, so a stall followed by a burst cannot run unbounded work on
/// the audio queue; skipped hops are simply not analysed.
final class EngineSoundPipeline {
    static let maxHopsPerFeed = 2

    let analyzer: EngineAnalyzer
    let monitor: RoughnessMonitor
    private var ring = SampleRing(capacity: PowerplantDSP.windowLength * 2)
    private var window = [Float](repeating: 0, count: PowerplantDSP.windowLength)
    private var sinceHop = 0
    private var clippedSinceHop = false

    init?(spec: PowerplantSpec, baseline: PowerplantBaseline = PowerplantBaseline()) {
        guard let a = EngineAnalyzer(spec: spec) else { return nil }
        analyzer = a
        monitor = RoughnessMonitor(baseline: baseline)
        assert(ring.capacity >= PowerplantDSP.windowLength)
        assert(window.count == PowerplantDSP.windowLength)
    }

    /// Feed resampled 4 kHz audio. `clipped` = the raw input chunk hit full scale.
    /// Returns the latest window result and assessment, or nil when no hop completed.
    func feed(_ samples: UnsafeBufferPointer<Float>, clipped: Bool, learn: Bool,
              inGrace: Bool = false) -> (EngineWindowResult, EngineSoundAssessment)? {
        ring.write(samples)
        sinceHop += samples.count
        clippedSinceHop = clippedSinceHop || clipped
        var latest: (EngineWindowResult, EngineSoundAssessment)?
        var hops = 0
        while sinceHop >= PowerplantDSP.hopLength && hops < EngineSoundPipeline.maxHopsPerFeed {
            sinceHop -= PowerplantDSP.hopLength
            hops += 1
            guard ring.count >= PowerplantDSP.windowLength else { continue }
            latest = analyzeNewest(learn: learn, inGrace: inGrace)
        }
        if sinceHop >= PowerplantDSP.hopLength { sinceHop = 0 }   // drop backlog beyond the bound
        assert(hops <= EngineSoundPipeline.maxHopsPerFeed)
        return latest
    }

    private func analyzeNewest(learn: Bool, inGrace: Bool) -> (EngineWindowResult, EngineSoundAssessment)? {
        let ok = window.withUnsafeMutableBufferPointer { ring.copyNewest(into: $0) }
        guard ok else { return nil }
        let r = window.withUnsafeBufferPointer {
            analyzer.analyze($0, previousRPM: monitor.trackingRPM, clipped: clippedSinceHop)
        }
        clippedSinceHop = false
        return (r, monitor.update(r, learn: learn, inGrace: inGrace))
    }

    /// Forget buffered audio (between duty-cycle windows the microphone is off; stale samples
    /// spliced to new ones would fake a discontinuity).
    func resetAudio() {
        ring.reset()
        sinceHop = 0
        clippedSinceHop = false
        monitor.forgetTracking()
    }
}
