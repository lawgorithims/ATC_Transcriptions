import Foundation

/// Why there has been no look for a while, and for how long each reason stood in the way.
///
/// The banner names what stands in the way now, and the report what did so for most of the time: an app that was away for twenty minutes and then
/// needs two starts of the microphone was away, and its microphone is fine.
///
/// CODING STANDARD: Power of Ten. One number for each reason.
struct EngineSilence {
    typealias Why = EngineFlightReport.Gap.Why
    /// The banner names a reason once it has stood for so many seconds: the first start of the microphone can fail.
    static let standsFor = 30.0
    /// So many seconds without a look, although nothing stood in the way: then the microphone keeps stopping.
    static let longestFree = 120.0

    /// The reason at the last tick, when that was, and the last reason of this silence. It stays: a microphone that fails again and again works in
    /// between.
    private var now: Why?, at = Double.nan, last: Why?
    /// Seconds since the last look for each reason, and those in which nothing stood in the way.
    private var seconds = [Double](repeating: 0, count: Why.allCases.count), free = 0.0
    /// Since when it could have listened: the last look, or the return from another app.
    private(set) var since = 0.0

    /// On each tick. The time since the last one belongs to what was the reason then: an app that is away gets no tick.
    mutating func follow(_ why: Why?, at time: Double) {
        let passed = at.isFinite ? max(0, time - at) : 0
        if let now { seconds[EngineSilence.place(now)] += passed } else { free += passed }
        if now == .hidden && why != .hidden { since = time }
        if let why { last = why }
        now = why
        at = time
        assert(passed.isFinite && free >= 0)
    }

    /// A look that ended at this time is complete.
    mutating func end(at time: Double) {
        for i in 0..<seconds.count { seconds[i] = 0 }
        free = 0
        last = nil
        at = time
        since = time
        assert(most == nil)
    }

    /// For the banner. nil: nothing has stood in the way for long enough to name it.
    var why: Why? {
        guard let why = now ?? (free >= EngineSilence.longestFree ? .microphone : last) else { return nil }
        return stood(why) >= EngineSilence.standsFor ? why : nil
    }

    /// For the report: the reason for most of it. nil: nobody knows.
    var most: Why? {
        var best: Why?, longest = 0.0
        for why in Why.allCases where stood(why) > longest {
            best = why
            longest = stood(why)
        }
        assert(best == nil || longest > 0)
        return best
    }

    private func stood(_ why: Why) -> Double {
        seconds[EngineSilence.place(why)] + (why == .microphone && free >= EngineSilence.longestFree ? free : 0)
    }

    private static func place(_ why: Why) -> Int {
        let i = Why.allCases.firstIndex(of: why) ?? 0
        assert(Why.allCases[i] == why)
        return i
    }
}
