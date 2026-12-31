import Foundation

/// Microphone sound as it came, on its way from the audio thread to a recording (`EngineRecorder`): the first channel, at
/// the hardware's rate, 16 bits. The listener itself works on the 4 kHz sound in `EngineCaptureBuffer`. A recording keeps
/// what that was made from, so that later versions of the listener can be tried on it.
///
/// CODING STANDARD: Power of Ten, as `EngineCaptureBuffer`: storage is allocated once, and one lock is held for a
/// bounded copy. When nobody takes the sound for `capacity` samples, the oldest are overwritten, and `take`
/// reports how many.
final class EngineRawBuffer {
    /// 8 s at 48 kHz: sixteen listener ticks.
    static let defaultCapacity = 8 * 48_000

    let capacity: Int
    private let lock = NSLock()
    private var ring: [Int16]
    private var head = 0            // where the next sample goes
    private var pending = 0
    private var lost = 0
    private var gap = 0
    private var isHole = false
    /// Samples in the shortest and the longest block that came: the hardware decides.
    private var shortest = Int.max, longest = 0

    init(capacity: Int = EngineRawBuffer.defaultCapacity) {
        precondition(capacity > 0)
        self.capacity = capacity
        ring = [Int16](repeating: 0, count: capacity)
        assert(ring.count == capacity)
    }

    /// Audio thread. The loop is as long as one block of the hardware.
    func write(_ samples: UnsafeBufferPointer<Float>) {
        guard samples.count > 0 else { return }
        lock.lock()
        for v in samples {
            ring[head] = Int16(max(-32_768, min(32_767, (v * 32_768).rounded())))       // as sound files count
            head = head + 1 == capacity ? 0 : head + 1
        }
        pending += samples.count
        if pending > capacity { lost += pending - capacity; pending = capacity }
        shortest = min(shortest, samples.count)
        longest = max(longest, samples.count)
        assert(head >= 0 && head < capacity)
        lock.unlock()
    }

    /// Audio thread. This many samples never came from the hardware. `isHole`: the listener forgets what it had heard
    /// (`EngineIntake.isHole`).
    func skip(_ samples: Int, isHole hole: Bool) {
        assert(samples > 0)
        lock.lock()
        gap += samples
        isHole = isHole || hole
        lock.unlock()
    }

    /// The oldest sound that nobody took yet, up to `dst.count` samples of it. Returns how many, how many were
    /// overwritten before them, how many are missing somewhere in what came since the last time, and whether one piece of that
    /// was a hole: two short ones are none, however long they are together.
    func take(into dst: UnsafeMutableBufferPointer<Int16>) -> (count: Int, lost: Int, gap: Int, isHole: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let n = min(pending, dst.count), missing = (lost, gap, isHole)
        var i = head - pending
        if i < 0 { i += capacity }
        for k in 0..<n {
            dst[k] = ring[i]
            i = i + 1 == capacity ? 0 : i + 1
        }
        pending -= n
        lost = 0
        gap = 0
        isHole = false
        assert(pending >= 0 && missing.0 >= 0)
        return (n, missing.0, missing.1, missing.2)
    }

    /// Samples in one block, shortest and longest; nil before the first.
    var blocks: ClosedRange<Int>? {
        lock.lock()
        defer { lock.unlock() }
        return longest > 0 ? shortest...longest : nil
    }

    func reset() {
        lock.lock()
        pending = 0
        lost = 0
        gap = 0
        isHole = false
        shortest = .max
        longest = 0
        assert(capacity == ring.count)
        lock.unlock()
    }
}
