import Foundation

/// The hand-off between the audio thread and the listener. The input tap writes 4 kHz samples here;
/// the listener drains them on its own 0.5 s tick. No closure crosses the boundary and nothing is
/// allocated after init: a fixed ring plus a "new samples" count and a sticky clipped flag, behind
/// one lock held for a bounded copy.
///
/// CODING STANDARD: Power of Ten. Every loop is bounded by `capacity`. If the listener falls behind
/// by more than `capacity` samples, the oldest are overwritten and `overflowed` reports it, rather
/// than the buffer growing.
final class EngineCaptureBuffer {
    /// 4 s at 4 kHz: eight listener ticks of slack.
    static let defaultCapacity = Int(PowerplantDSP.sampleRate) * 4

    let capacity: Int
    private let lock = NSLock()
    private var ring: SampleRing
    private var pending = 0
    private var clipped = false
    private var overflow = false
    private var hasSound = false
    private var written = 0
    /// How many samples had been written, since the app started, when the listener last took sound or dropped it. With
    /// this in its log, a recording gives the listener the same sound on each tick again. Only the listener reads it.
    private(set) var passed = 0

    init(capacity: Int = EngineCaptureBuffer.defaultCapacity) {
        precondition(capacity >= PowerplantDSP.hopLength, "buffer must hold at least one hop")
        self.capacity = capacity
        ring = SampleRing(capacity: capacity)
        assert(ring.capacity == capacity)
    }

    /// Audio thread. `clipped` = the raw (pre-resample) input touched full scale.
    func write(_ samples: UnsafeBufferPointer<Float>, clipped hit: Bool) {
        guard samples.count > 0 else { return }
        lock.lock()
        ring.write(samples)
        written += samples.count
        pending += samples.count
        if pending > capacity { pending = capacity; overflow = true }
        clipped = clipped || hit
        hasSound = hasSound || samples.contains { $0 != 0 }         // the first sample decides, as a rule
        assert(pending >= 0 && pending <= capacity)
        lock.unlock()
    }

    /// Audio thread. So much sound is missing before the next block that the two must not be analyzed as one.
    func noteHole() {
        lock.lock()
        overflow = true
        lock.unlock()
    }

    /// Listener tick. Copies up to `dst.count` of the newest unread samples to the front of `dst`,
    /// oldest first, and clears the pending count and flags. Returns how many were copied, whether
    /// any clipped, whether samples were lost since the last drain, and whether all were exactly zero: a microphone
    /// always hisses, so one that brings zeros is off.
    func drain(into dst: UnsafeMutableBufferPointer<Float>) -> (count: Int, clipped: Bool, overflowed: Bool, silent: Bool) {
        lock.lock()
        let n = min(pending, dst.count)
        var ok = true
        if n > 0, let base = dst.baseAddress {
            ok = ring.copyNewest(into: UnsafeMutableBufferPointer(start: base, count: n))
        }
        let result = (count: ok ? n : 0, clipped: clipped, overflowed: overflow || n < pending, silent: !hasSound)
        passed = written
        pending = 0
        clipped = false
        overflow = false
        hasSound = false
        lock.unlock()
        assert(result.count >= 0 && result.count <= dst.count)
        return result
    }

    /// Forget everything (the microphone was off; old audio must not be spliced to new).
    func reset() {
        lock.lock()
        ring.reset()
        passed = written
        pending = 0
        clipped = false
        overflow = false
        hasSound = false
        assert(ring.count == 0)
        lock.unlock()
    }
}
