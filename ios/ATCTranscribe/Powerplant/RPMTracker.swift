import Foundation

/// The order arithmetic for one validated `PowerplantSpec`.
struct EngineOrders: Equatable {
    /// Firing events per crank revolution (2 for a 4-cylinder, 3 for a 6-cylinder).
    let fire: Double
    /// Blade-pass tone per crank revolution (blades x gear ratio).
    let step: Double
    /// True when the prop's lines do not land on the firing grid (geared engines, odd blade counts).
    let propOffGrid: Bool
    let rpmMin: Double
    let rpmMax: Double

    /// nil when the spec is invalid: the listener refuses to guess an engine it cannot place.
    init?(_ spec: PowerplantSpec) {
        guard spec.isValid else { return nil }
        fire = spec.firingOrder
        step = spec.bladePassOrder
        let r = step / fire
        propOffGrid = abs(r - r.rounded(.toNearestOrEven)) > 1e-6
        rpmMin = Double(spec.rpmMin)
        rpmMax = Double(spec.rpmMax)
        assert(fire >= 2 && step > 0)
        assert(rpmMin < rpmMax)
    }

    /// True when `order` is one of the prop's blade-pass harmonics.
    func isPropOrder(_ order: Double) -> Bool {
        let k = (order / step).rounded(.toNearestOrEven)
        return k >= 1 && abs(order - k * step) < 0.05
    }

    /// True when `order` is a whole multiple of the firing order (a healthy-engine line).
    func isFiringOrder(_ order: Double) -> Bool {
        let r = order / fire
        return abs(r - r.rounded(.toNearestOrEven)) < 1e-6
    }
}

struct RPMEstimate: Equatable {
    /// NaN when nothing engine-like was found.
    let rpm: Double
    /// Line-over-gap contrast of the chosen template, log10 units (x10 = dB).
    let confidence: Double
}

/// Where to look for the engine's RPM in a window.
///
/// Half, double and 3:2 readings fit some engines' sound nearly as well as the truth (three blades on
/// four cylinders, geared, eight cylinders), so the surest guard is not to search where the engine
/// cannot be.
enum RPMSearch: Equatable {
    /// Within 15% of the last window, or anywhere after a gap. Only the tests use it, for the comparison with the Python reference.
    case nearLast
    /// Idle to redline, afresh each window. For a throttle that may move: a lock follows it onto half
    /// or double the RPM and stays there.
    case anywhere
    /// Only this RPM range, afresh each window. For a mag check, where the power setting is known.
    case within(ClosedRange<Double>)
}

/// Finds crank RPM in a power spectrum with no tachometer.
///
/// Port of `track_rpm` in `python-legacy/powerplant/detector.py`; read that file's docstrings for
/// the why. In short:
///  1. score every candidate crank rate on a 0.05 Hz grid by its firing + prop lines over the
///     quarter-order gaps (where no engine line can be, healthy or not);
///  2. take the best local peak, or a lower near-best one whose extra lines are real firing lines
///     (octave-up guard);
///  3. climb out of a sub-harmonic when the chosen candidate's extra lines are much weaker than the
///     shared ones: those are a rough engine's half-order lines, not firing lines.
/// With a previous RPM the search is limited to +/-15% around it; with a `band`, to that band.
///
/// From idle to redline, without a `band`, steps 2 and 3 compare each line with others of its kind only:
/// exhaust, prop or both. At idle the prop is louder than the exhaust, so the firing lines between its own
/// look like a rough engine's. Of 5,200 simulated windows (2026-12-30) 20% read 1/2, 2/3, 1.5, 2 or 3 times
/// the RPM with `Rules.band`, and 4% with `Rules.wide`. In the mag check's range it is the other way round,
/// 0.3% against 0.7%, so the mag check asks both (`EngineAnalyzer.clearlyBetter`).
///
/// CODING STANDARD: Power of Ten, as `EngineSpectrum`. Grid buffers are sized once from the spec.
final class RPMTracker {
    static let peakHalfWidth = 0.05
    static let extraLineDrop = 0.5
    static let faultLineDrop = 0.75
    static let trackWindow = 0.15
    /// With a range to look in, RPM can be this much over the redline: a fixed-pitch prop speeds up in a descent.
    static let overRedline = 1.05
    private static let maxHarmonics = 64
    private static let maxGaps = 128
    /// Dead cylinder: a 4-cyl looks like E/2 or E/4, a 6-cyl like E/2 or E/3.
    private static let upMultiples: [Double] = [2, 3]

    /// How to decide between an RPM and its multiples, in log10 units.
    private struct Rules {
        /// Step 2 looks at lower peaks that score no more than this below the best.
        let octaveMargin: Double
        /// Step 3 climbs to an RPM that scores no more than this below.
        let climbMargin: Double
        /// Both compare lines of the same kind only.
        let isByKind: Bool

        static let band = Rules(octaveMargin: 0.5, climbMargin: .infinity, isByKind: false)
        static let wide = Rules(octaveMargin: 0.3, climbMargin: 0.2, isByKind: true)
    }

    let orders: EngineOrders
    private let capacity: Int
    private var grid: [Double]
    private(set) var scores: [Double]
    private var peaks: [Int]
    private var gridCount = 0
    private var peakCount = 0
    /// Extra and shared lines of each kind, in turn (`extraVsSharedByKind`).
    private var lineSum = [Double](repeating: 0, count: 6)
    private var lineCount = [Int](repeating: 0, count: 6)

    init(orders: EngineOrders) {
        self.orders = orders
        let span = (orders.rpmMax * RPMTracker.overRedline - orders.rpmMin) / 60 + PowerplantDSP.gridHz
        capacity = Int((span / PowerplantDSP.gridHz).rounded(.up)) + 2
        grid = [Double](repeating: 0, count: capacity)
        scores = [Double](repeating: -.infinity, count: capacity)
        peaks = [Int](repeating: 0, count: capacity)
        assert(capacity > 2 && capacity < 100_000)
        assert(grid.count == scores.count)
    }

    /// Track RPM in `logPower` (length `specCount`). `previousRPM` NaN = fresh acquisition.
    func track(_ logPower: UnsafeBufferPointer<Float>, previousRPM: Double,
               band: ClosedRange<Double>? = nil) -> RPMEstimate {
        guard logPower.count == PowerplantDSP.specCount else { return RPMEstimate(rpm: .nan, confidence: 0) }
        fillGrid(previousRPM: previousRPM, band: band)
        guard gridCount > 2 else { return RPMEstimate(rpm: .nan, confidence: 0) }
        for i in 0..<gridCount { scores[i] = templateScore(logPower, crankHz: grid[i]) }
        findPeaks()
        guard peakCount > 0 else { return RPMEstimate(rpm: .nan, confidence: 0) }
        let rules = band == nil ? Rules.wide : Rules.band
        let chosen = moveUp(logPower, from: choose(logPower, rules), rules)
        assert(chosen >= 0 && chosen < gridCount)
        return RPMEstimate(rpm: refine(chosen) * 60, confidence: scores[chosen])
    }

    /// How well every crank rate of `band` fits, in `scores` from its start. The first rate, and how many there are; nil when there are too few.
    func fits(_ logPower: UnsafeBufferPointer<Float>, band: ClosedRange<Double>) -> (lowest: Double, count: Int)? {
        guard logPower.count == PowerplantDSP.specCount else { return nil }
        fillGrid(previousRPM: .nan, band: band)
        guard gridCount > 2 else { return nil }
        for i in 0..<gridCount { scores[i] = templateScore(logPower, crankHz: grid[i]) }
        assert(gridCount <= scores.count)
        return (grid[0], gridCount)
    }

    // MARK: grid

    /// numpy `arange(lo, hi + g/2, g)`, clipped to the preallocated capacity.
    private func fillGrid(previousRPM: Double, band: ClosedRange<Double>?) {
        var lo = max(orders.rpmMin, band?.lowerBound ?? 0) / 60
        var hi = min(band == nil ? orders.rpmMax : orders.rpmMax * RPMTracker.overRedline, band?.upperBound ?? .infinity) / 60
        if previousRPM.isFinite && previousRPM > 0 {
            lo = max(lo, previousRPM / 60 * (1 - RPMTracker.trackWindow))
            hi = min(hi, previousRPM / 60 * (1 + RPMTracker.trackWindow))
        }
        let g = PowerplantDSP.gridHz
        let n = hi >= lo ? Int(((hi + g / 2 - lo) / g).rounded(.up)) : 0
        gridCount = min(max(n, 0), capacity)
        for i in 0..<gridCount { grid[i] = lo + Double(i) * g }
        assert(gridCount <= capacity)
    }

    // MARK: scoring

    private func band(_ f: Double) -> Bool { f >= PowerplantDSP.fMin && f <= PowerplantDSP.fMax }

    private func top(_ order: Double, _ e: Double) -> Bool {
        order > PowerplantDSP.maxOrder || order * e > PowerplantDSP.fMax
    }

    /// log10 power of the strongest bin within +/-2 bins of `f`. Written out, because this is most of the work of a
    /// search: with a loop here, a debug build and its tests take two to four times as long.
    private func peakLog(_ lp: UnsafeBufferPointer<Float>, _ f: Double) -> Double {
        let b = Int((f / PowerplantDSP.binHz).rounded(.toNearestOrEven))
        guard b >= 2 && b + 2 < lp.count else { return -.infinity }
        var m = lp[b]
        if lp[b - 2] > m { m = lp[b - 2] }
        if lp[b - 1] > m { m = lp[b - 1] }
        if lp[b + 1] > m { m = lp[b + 1] }
        if lp[b + 2] > m { m = lp[b + 2] }
        return Double(m)
    }

    /// Mean log-power on the candidate's firing + prop lines minus mean on its quarter-order gaps.
    private func templateScore(_ lp: UnsafeBufferPointer<Float>, crankHz e: Double) -> Double {
        var onSum = 0.0, onN = 0, offSum = 0.0, offN = 0
        for k in 1..<RPMTracker.maxHarmonics {
            let o = Double(k) * orders.fire
            if top(o, e) { break }
            if band(o * e) { onSum += peakLog(lp, o * e); onN += 1 }
        }
        if orders.propOffGrid {
            for k in 1..<RPMTracker.maxHarmonics {
                let o = Double(k) * orders.step
                if top(o, e) { break }
                if band(o * e) { onSum += peakLog(lp, o * e); onN += 1 }
            }
        }
        for m in 0..<RPMTracker.maxGaps {
            let gap = (Double(m) + 0.5) * 0.5
            if top(gap, e) { break }
            if band(gap * e) && !orders.isPropOrder(gap) { offSum += peakLog(lp, gap * e); offN += 1 }
        }
        guard onN >= 3, offN >= 3 else { return -.infinity }
        return onSum / Double(onN) - offSum / Double(offN)
    }

    // MARK: peak selection

    /// A grid point is a peak when it is the max within +/-5% in crank rate.
    private func findPeaks() {
        peakCount = 0
        for i in 0..<gridCount where scores[i].isFinite {
            let reach = RPMTracker.peakHalfWidth * grid[i]
            var isPeak = true
            var j = i - 1
            while isPeak && j >= 0 && grid[i] - grid[j] <= reach { isPeak = scores[j] <= scores[i]; j -= 1 }
            j = i + 1
            while isPeak && j < gridCount && grid[j] - grid[i] <= reach { isPeak = scores[j] <= scores[i]; j += 1 }
            if isPeak { peaks[peakCount] = i; peakCount += 1 }
        }
        assert(peakCount <= gridCount)
    }

    /// Best peak, unless a lower near-best peak's extra lines are real firing lines.
    private func choose(_ lp: UnsafeBufferPointer<Float>, _ rules: Rules) -> Int {
        assert(peakCount > 0)
        var best = peaks[0]
        for p in 0..<peakCount where scores[peaks[p]] > scores[best] { best = peaks[p] }
        for p in 0..<peakCount {                       // peaks are already in ascending crank rate
            let i = peaks[p]
            if i == best || grid[i] >= grid[best] { break }
            if scores[i] < scores[best] - rules.octaveMargin { continue }
            if extraLines(lp, low: grid[i], high: grid[best], rules) >= -RPMTracker.extraLineDrop { return i }
        }
        assert(best < gridCount)
        return best
    }

    /// How much stronger `low`'s lines are where `high` has none than where it has one, in log10 units. NaN,
    /// which decides nothing, when there is nothing to compare.
    private func extraLines(_ lp: UnsafeBufferPointer<Float>, low: Double, high: Double, _ rules: Rules) -> Double {
        assert(low > 0 && low < high)
        return rules.isByKind ? extraVsSharedByKind(lp, low: low, high: high) : extraVsShared(lp, low: low, high: high)
    }

    /// Every line of `low`, firing and prop, against the shared ones of its kind.
    private func extraVsSharedByKind(_ lp: UnsafeBufferPointer<Float>, low: Double, high: Double) -> Double {
        for s in 0..<lineSum.count { lineSum[s] = 0; lineCount[s] = 0 }
        for k in 1..<RPMTracker.maxHarmonics {
            let fire = Double(k) * orders.fire, prop = Double(k) * orders.step
            addLine(lp, fire, low: low, high: high, kind: orders.isPropOrder(fire) ? 2 : 0)
            if !isNearFiring(prop) { addLine(lp, prop, low: low, high: high, kind: 1) }
        }
        var sum = 0.0, count = 0
        for extra in stride(from: 0, to: lineSum.count, by: 2) where lineCount[extra] > 0 && lineCount[extra + 1] > 0 {
            let n = lineCount[extra]
            sum += lineSum[extra] - Double(n) * lineSum[extra + 1] / Double(lineCount[extra + 1])
            count += n
        }
        assert(count < 2 * RPMTracker.maxHarmonics)
        return count > 0 ? sum / Double(count) : .nan
    }

    /// Count a line of `low`: does `high` have one there too?
    private func addLine(_ lp: UnsafeBufferPointer<Float>, _ order: Double, low: Double, high: Double, kind: Int) {
        assert(kind >= 0 && 2 * kind + 1 < lineSum.count)
        guard !top(order, low), band(order * low) else { return }
        let atHigh = order * low / high
        let s = 2 * kind + (isNearFiring(atHigh) || orders.isPropOrder(atHigh) ? 1 : 0)
        lineSum[s] += peakLog(lp, order * low)
        lineCount[s] += 1
    }

    private func isNearFiring(_ order: Double) -> Bool {
        let ratio = order / orders.fire, r = ratio.rounded(.toNearestOrEven)
        return r >= 1 && abs(ratio - r) < 0.02
    }

    /// `low`'s firing lines only, whatever the prop does.
    private func extraVsShared(_ lp: UnsafeBufferPointer<Float>, low: Double, high: Double) -> Double {
        var sharedSum = 0.0, sharedN = 0, extraSum = 0.0, extraN = 0
        for k in 1..<RPMTracker.maxHarmonics {
            let o = Double(k) * orders.fire
            if top(o, low) { break }
            let f = o * low
            guard band(f) else { continue }
            if isNearFiring(f / high) {
                sharedSum += peakLog(lp, f); sharedN += 1
            } else {
                extraSum += peakLog(lp, f); extraN += 1
            }
        }
        guard sharedN > 0, extraN > 0 else { return .nan }
        return extraSum / Double(extraN) - sharedSum / Double(sharedN)
    }

    /// Best-scoring grid index within +/-2% of `target`, or -1.
    private func nearBest(_ target: Double) -> Int {
        var best = -1
        for i in 0..<gridCount where abs(grid[i] - target) <= 0.02 * target && scores[i].isFinite {
            if best < 0 || scores[i] > scores[best] { best = i }
        }
        return best
    }

    /// Climb out of a sub-harmonic (E/2, E/3, E/4) left by a rough engine's half-order lines.
    private func moveUp(_ lp: UnsafeBufferPointer<Float>, from start: Int, _ rules: Rules) -> Int {
        var i = start
        for _ in 0..<3 {
            var moved = false
            for m in RPMTracker.upMultiples {
                let j = nearBest(m * grid[i])
                guard j >= 0, scores[j] >= scores[i] - rules.climbMargin else { continue }
                if extraLines(lp, low: grid[i], high: grid[j], rules) < -RPMTracker.faultLineDrop {
                    i = j; moved = true; break
                }
            }
            if !moved { break }
        }
        assert(i >= 0 && i < gridCount)
        return i
    }

    /// Parabolic refinement of the chosen grid point.
    private func refine(_ i: Int) -> Double {
        var e = grid[i]
        guard i > 0, i < gridCount - 1, scores[i - 1].isFinite, scores[i + 1].isFinite else { return e }
        let a = scores[i - 1], b = scores[i], c = scores[i + 1]
        let den = a - 2 * b + c
        if den < 0 { e += 0.5 * (a - c) / den * PowerplantDSP.gridHz }
        assert(e.isFinite)
        return e
    }
}
