import Foundation

/// RPM of one look in flight, from half the redline up.
///
/// Four windows of the look say how well each RPM of the range fits them, and the mean of the four decides: noise favors another RPM in each
/// window, the engine the same one in all of them.
///
/// A fault makes this harder. A cylinder that stops puts tones between the beats, and then half or two thirds of the RPM fit nearly as well.
/// So the looks before count too. An RPM that fitted until now has a lead over one nearby, where RPM goes when somebody moves the throttle or
/// a cylinder stops, and a larger lead over all others. It is never larger than `farCost`, so a wrong start is given up after a look or two.
///
/// In 115,000 looks at simulated engines of 29 kinds, RPM was within 1.5% in 99.5% of those at a healthy engine in normal flight, in 97% of those
/// at a faulty one, and in 92% with the throttle well back. There an engine that turns slower than half its redline is read at twice its RPM.
///
/// CODING STANDARD: Power of Ten. The arrays are sized once, and loops run over the crank rates of the range.
struct RPMFinder {
    /// Windows of a look that are searched.
    static let windows = 4
    /// The lines of an engine that is heard stand out by at least this much (log10 units).
    static let leastFit = 0.15
    /// RPM that moved by less than this is still the same RPM.
    static let same = 0.012
    /// Where RPM can go from one look to the next, as a share of it, ...
    static let near = 0.75...1.2
    /// ... and what it costs an RPM to be there, or anywhere else (log10 units).
    static let nearCost = 0.15
    static let farCost = 0.6
    /// A rate with too few lines to be judged. Its fit is minus infinity, and one such window must not decide for all.
    private static let worstFit = -1.0

    /// The rates are `lowest` and then steps of `PowerplantDSP.gridHz`.
    private var lowest = 0.0
    private var count = 0
    /// Fits of this look's windows so far, added up.
    private var sum: [Double]
    private var added = 0
    /// How well each rate has fitted until now, the best one 0. It means nothing before the first look (`best` below 0).
    private var belief: [Double]
    private var next: [Double]
    private var best = -1

    init(capacity: Int) {
        assert(capacity > 2 && capacity < 100_000)
        sum = [Double](repeating: 0, count: capacity)
        belief = [Double](repeating: 0, count: capacity)
        next = [Double](repeating: 0, count: capacity)
        assert(sum.count == belief.count)
    }

    /// A new look: forget the windows of the last one, and keep what they said.
    mutating func begin() {
        assert(added <= RPMFinder.windows)
        for i in 0..<count { sum[i] = 0 }
        added = 0
    }

    /// How well `count` rates from `lowest` up fit one window. False when they are not the rates of the looks before.
    mutating func add(_ fits: [Double], count n: Int, lowest low: Double) -> Bool {
        guard n > 2, n <= sum.count, n <= fits.count, low > 0, added < RPMFinder.windows else { return false }
        guard count == 0 || (count == n && lowest == low) else { return false }
        count = n
        lowest = low
        for i in 0..<n { sum[i] += max(fits[i], RPMFinder.worstFit) }
        added += 1
        return true
    }

    /// RPM of the look; NaN when nothing in it sounds like an engine.
    mutating func decide() -> Double {
        guard added == RPMFinder.windows, count > 2 else { return .nan }
        var top = 0
        for i in 0..<count {
            next[i] = sum[i] / Double(RPMFinder.windows) + lead(i)
            if next[i] > next[top] { top = i }
        }
        let most = next[top]
        for i in 0..<count { belief[i] = next[i] - most }
        best = top
        // What the looks before said is as wide as `same`. The RPM of this look is where it fits best within that.
        let reach = steps(RPMFinder.same / 2, at: top)
        var at = top
        for i in max(top - reach, 0)...min(top + reach, count - 1) where sum[i] > sum[at] { at = i }
        assert(at >= 0 && at < count)
        return sum[at] > RPMFinder.leastFit * Double(RPMFinder.windows) ? rate(at) * 60 : .nan
    }

    private func rate(_ i: Int) -> Double { lowest + Double(i) * PowerplantDSP.gridHz }

    /// Steps of the grid in a share of rate `i`.
    private func steps(_ share: Double, at i: Int) -> Int {
        assert(share > 0 && share < 0.1)
        return Int((share * rate(i) / PowerplantDSP.gridHz).rounded())
    }

    /// What the looks before say about rate `i`: 0 for the best one, never less than `-farCost`.
    private func lead(_ i: Int) -> Double {
        assert(i >= 0 && i < count)
        guard best >= 0 else { return 0 }
        let reach = steps(RPMFinder.same, at: i)
        var most = RPMFinder.near.contains(rate(i) / rate(best)) ? -RPMFinder.nearCost : -RPMFinder.farCost
        for j in max(i - reach, 0)...min(i + reach, count - 1) where belief[j] > most { most = belief[j] }
        assert(most <= 0)
        return most
    }
}
