import Foundation

/// Run-up magneto check, measured by ear. The pilot taps BOTH, L, R as they switch; the listener
/// collects RPM and half-order ratio for each position and compares them against the limits the
/// pilot's POH gives (defaults are Lycoming SI 1132B: 175 RPM max drop, 50 RPM max difference).
///
/// This is the cleanest use of the listener: on the ground, at a fixed RPM, with the pilot watching
/// the tach. It needs no flight baseline, because BOTH is the baseline.
///
/// CODING STANDARD: Power of Ten. Each position keeps at most `maxSamples` windows in a
/// preallocated buffer (60 s at 2 windows/s); extra windows are ignored, not appended.
struct MagCheckAssist {
    enum Position: Int, CaseIterable { case both = 0, left, right }

    struct Limits: Equatable {
        var maxDropRPM = 175.0
        var maxDifferenceRPM = 50.0
        /// Less than this on a mag is "no drop": the classic sign of a broken P-lead, a mag that
        /// stays live with the key off.
        var minDropRPM = 10.0
        /// A mag position this much rougher (half-order ratio, dB) than BOTH suggests a fouled plug:
        /// on that mag the cylinder has no working spark.
        ///
        /// Set from a simulated run-up (python-legacy/powerplant, 2026-11-14): BOTH against one mag
        /// 50–150 RPM lower, across four engines. With the LOCAL half-order ratio a healthy mag
        /// rose at most 4.7 dB from the RPM drop alone, and a mag that leaves a cylinder unfired
        /// rose at least 8.3 dB (the geared engine; 13+ on the others). 6.5 is the midpoint.
        /// Revisit with real run-up recordings.
        var roughnessRiseDB = 6.5
    }

    enum Finding: Equatable {
        case dropExceeds(Position, dropRPM: Double)
        case differenceExceeds(differenceRPM: Double)
        case noDrop(Position)
        case rougherOn(Position, riseDB: Double)
    }

    struct Summary: Equatable {
        let rpmBoth: Double
        let dropLeft: Double
        let dropRight: Double
        let findings: [Finding]
        var withinLimits: Bool { findings.isEmpty }
    }

    /// Each position's order comb, averaged over the windows held there (power mean per line, dB re
    /// the mean firing line). The result screen draws these side by side, so "rougher on the right
    /// mag" is visible as the right panel's between-firing lines standing up, not just a sentence.
    struct Comb: Equatable {
        let kinds: [EngineDisplayFrame.Kind]
        /// [position][slot], NaN where the line was never in band.
        let lineDB: [[Double]]
        /// Mean (in dB) of the between-firing lines per position, each against its neighbouring firing
        /// lines: the detector's half-order ratio, on the comb's own data.
        let betweenDB: [Double]
    }

    static let maxSamples = 120
    static let minSamples = 4          // 2 s of steady windows per position

    var limits = Limits()
    private var rpm = [[Double]](repeating: [Double](repeating: 0, count: MagCheckAssist.maxSamples), count: 3)
    private var hor = [[Double]](repeating: [Double](repeating: 0, count: MagCheckAssist.maxSamples), count: 3)
    private var counts = [0, 0, 0]
    private var combSum = [[Double]](repeating: [Double](repeating: 0, count: EngineDisplayFrame.slots), count: 3)
    private var combN = [[Int]](repeating: [Int](repeating: 0, count: EngineDisplayFrame.slots), count: 3)
    private var combKinds = [EngineDisplayFrame.Kind](repeating: .between, count: EngineDisplayFrame.slots)

    init(limits: Limits = Limits()) { self.limits = limits }

    /// Record one window for the position the pilot has selected. Unmeasured or low-confidence
    /// windows (switching transients) are skipped.
    /// `frame`, when given, must already hold this window (`EngineAnalyzer.render`); its comb is
    /// added to the position's average under the same acceptance rule as the RPM.
    mutating func record(_ r: EngineWindowResult, at p: Position, frame: EngineDisplayFrame? = nil) {
        guard r.isMeasured, !r.clipped, r.confidence >= RoughnessMonitor.minConfidence else { return }
        let i = p.rawValue
        guard counts[i] < MagCheckAssist.maxSamples else { return }
        rpm[i][counts[i]] = r.rpm
        hor[i][counts[i]] = r.horDB
        counts[i] += 1
        if let frame { addComb(frame, i) }
        assert(counts[i] <= MagCheckAssist.maxSamples)
    }

    private mutating func addComb(_ f: EngineDisplayFrame, _ i: Int) {
        assert(f.lineDB.count == EngineDisplayFrame.slots)
        for k in 0..<EngineDisplayFrame.slots {
            combKinds[k] = f.kinds[k]
            guard f.lineDB[k].isFinite else { continue }
            combSum[i][k] += pow(10, f.lineDB[k] / 10)
            combN[i][k] += 1
        }
    }

    /// The three averaged combs; nil until every position has `minSamples` windows. Builds new
    /// arrays: call once per run-up (with `summary()`), not per window.
    func comb() -> Comb? {
        guard counts.allSatisfy({ $0 >= MagCheckAssist.minSamples }) else { return nil }
        var lines = [[Double]](repeating: [Double](repeating: .nan, count: EngineDisplayFrame.slots), count: 3)
        var between = [Double](repeating: .nan, count: 3)
        for p in 0..<3 {
            var bSum = 0.0, bN = 0
            for k in 0..<EngineDisplayFrame.slots where combN[p][k] > 0 {
                lines[p][k] = 10 * log10(combSum[p][k] / Double(combN[p][k]))
                if combKinds[k] == .between { bSum += lines[p][k]; bN += 1 }
            }
            if bN > 0 { between[p] = bSum / Double(bN) }
        }
        assert(lines.count == 3 && between.count == 3)
        return Comb(kinds: combKinds, lineDB: lines, betweenDB: between)
    }

    func sampleCount(_ p: Position) -> Int { counts[p.rawValue] }

    /// nil until every position has `minSamples` windows.
    func summary() -> Summary? {
        guard counts.allSatisfy({ $0 >= MagCheckAssist.minSamples }) else { return nil }
        let both = median(rpm[0], counts[0])
        let dropL = both - median(rpm[1], counts[1])
        let dropR = both - median(rpm[2], counts[2])
        var findings: [Finding] = []
        appendDropFindings(dropL, .left, &findings)
        appendDropFindings(dropR, .right, &findings)
        if abs(dropL - dropR) > limits.maxDifferenceRPM { findings.append(.differenceExceeds(differenceRPM: abs(dropL - dropR))) }  // p10: alloc-ok once per run-up, not per window
        let horBoth = median(hor[0], counts[0])
        for p in [Position.left, .right] {
            let rise = median(hor[p.rawValue], counts[p.rawValue]) - horBoth
            if rise > limits.roughnessRiseDB { findings.append(.rougherOn(p, riseDB: rise)) }  // p10: alloc-ok once per run-up, not per window
        }
        assert(findings.count <= 6)
        return Summary(rpmBoth: both, dropLeft: dropL, dropRight: dropR, findings: findings)
    }

    private func appendDropFindings(_ drop: Double, _ p: Position, _ out: inout [Finding]) {
        if drop > limits.maxDropRPM { out.append(.dropExceeds(p, dropRPM: drop)) }  // p10: alloc-ok once per run-up, not per window
        if drop < limits.minDropRPM { out.append(.noDrop(p)) }  // p10: alloc-ok once per run-up, not per window
    }

    /// Median of the first `n` values (copy is fine here: called once per run-up, not per window).
    private func median(_ v: [Double], _ n: Int) -> Double {
        guard n > 0 else { return .nan }
        let s = v.prefix(n).sorted()  // p10: alloc-ok once per run-up, not per window
        return n % 2 == 1 ? s[n / 2] : 0.5 * (s[n / 2 - 1] + s[n / 2])
    }
}
