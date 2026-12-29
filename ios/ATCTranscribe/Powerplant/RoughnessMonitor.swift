import Foundation

/// Welford running mean/variance, bounded: at `cap` samples the history weight is halved, so the
/// baseline keeps adapting slowly to normal drift (an EWMA in effect) and `n` never grows without
/// limit.
struct RunningStat: Codable, Equatable {
    static let cap = 4_000
    private(set) var n = 0
    private(set) var mean = 0.0
    private(set) var m2 = 0.0

    mutating func add(_ v: Double) {
        guard v.isFinite else { return }
        if n >= RunningStat.cap { n /= 2; m2 *= 0.5 }
        n += 1
        let d = v - mean
        mean += d / Double(n)
        m2 += d * (v - mean)
        assert(n <= RunningStat.cap && m2 >= -1e-9)
    }

    /// Chan et al. parallel combination.
    mutating func merge(_ o: RunningStat) {
        guard o.n > 0 else { return }
        let total = n + o.n
        let d = o.mean - mean
        mean += d * Double(o.n) / Double(total)
        m2 += o.m2 + d * d * Double(n) * Double(o.n) / Double(total)
        n = total
        assert(n > 0)
    }

    /// Sample standard deviation (0 below two samples).
    var std: Double { n > 1 ? (m2 / Double(n - 1)).squareRoot() : 0 }

    func z(_ v: Double, minStd: Double) -> Double {
        let std = n > 1 ? (m2 / Double(n - 1)).squareRoot() : 0
        return (v - mean) / max(std, minStd)
    }
}

/// What this aircraft's engine normally sounds like, per 100-RPM band. Fixed-size and Codable so it
/// can be stored with the aircraft profile.
struct PowerplantBaseline: Codable, Equatable {
    static let binRPM = 100.0
    static let binCount = 64            // up to 6,400 RPM
    static let minWindows = 30
    static let minStdDB = 0.75

    private(set) var hor = [RunningStat](repeating: RunningStat(), count: PowerplantBaseline.binCount)
    private(set) var floor = [RunningStat](repeating: RunningStat(), count: PowerplantBaseline.binCount)

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let h = try c.decode([RunningStat].self, forKey: .hor)
        let f = try c.decode([RunningStat].self, forKey: .floor)
        // Rule 7: a stored baseline of the wrong shape is discarded, not indexed out of bounds.
        if h.count == PowerplantBaseline.binCount && f.count == PowerplantBaseline.binCount {
            hor = h; floor = f
        }
        assert(hor.count == PowerplantBaseline.binCount && floor.count == PowerplantBaseline.binCount)
    }

    private func bin(_ rpm: Double) -> Int? {
        guard rpm.isFinite, rpm >= 0 else { return nil }
        let k = Int(rpm / PowerplantBaseline.binRPM)
        return k < PowerplantBaseline.binCount ? k : nil
    }

    mutating func learn(_ r: EngineWindowResult) {
        guard r.isMeasured, let k = bin(r.rpm) else { return }
        hor[k].add(r.horDB)
        floor[k].add(r.floorDB)
        assert(hor[k].n == floor[k].n)
    }

    /// Pooled stats of the RPM band and its neighbours (tracker jitter straddles band edges).
    private func pooled(_ k: Int) -> (RunningStat, RunningStat) {
        var h = RunningStat(), f = RunningStat()
        for j in max(k - 1, 0)...min(k + 1, PowerplantBaseline.binCount - 1) {
            h.merge(hor[j]); f.merge(floor[j])
        }
        return (h, f)
    }

    /// (zHOR, zFloor), or nil when the pooled bands hold too little baseline to judge.
    func score(_ r: EngineWindowResult) -> (zHOR: Double, zFloor: Double)? {
        guard r.isMeasured, let k = bin(r.rpm) else { return nil }
        let (h, f) = pooled(k)
        guard h.n >= PowerplantBaseline.minWindows else { return nil }
        return (h.z(r.horDB, minStd: PowerplantBaseline.minStdDB), f.z(r.floorDB, minStd: PowerplantBaseline.minStdDB))
    }

    /// The pooled normal for the band around `rpm`, or nil while it holds too little to judge. For
    /// drawing "this engine's normal range" behind the live measurement.
    func normal(near rpm: Double) -> (hor: RunningStat, floor: RunningStat)? {
        guard let k = bin(rpm) else { return nil }
        let (h, f) = pooled(k)
        return h.n >= PowerplantBaseline.minWindows ? (h, f) : nil
    }

    /// Windows learned in the band around `rpm` (for "baseline 12/30" style progress).
    func windows(near rpm: Double) -> Int {
        guard let k = bin(rpm) else { return 0 }
        return pooled(k).0.n
    }
}

enum EngineSoundAssessment: Equatable {
    enum Reason: Equatable {
        case notMeasured, lowConfidence, rpmChanging, clipped, noBaseline, grace
    }
    /// Not judged this window, and why (shown to the pilot as "listening…", never as "normal").
    case noAssessment(Reason)
    case normal
    /// Persistently different from this aircraft's baseline. Advisory only.
    case differsFromBaseline(z: Double)
}

/// Gating + k-of-n persistence + slow baseline learning. Port of `Monitor` in
/// `python-legacy/powerplant/detector.py`.
///
/// CODING STANDARD: Power of Ten. History is a fixed ring of `of` flags.
final class RoughnessMonitor {
    static let minConfidence = 0.5     // 5 dB line-over-gap contrast
    static let maxSlewRPMPerS = 30.0
    static let zAlert = 4.0
    static let need = 3
    static let of = 5
    static let hopSeconds = Double(PowerplantDSP.hopLength) / PowerplantDSP.sampleRate

    private(set) var baseline: PowerplantBaseline
    private var history = [Bool](repeating: false, count: RoughnessMonitor.of)
    private var historyCount = 0
    private var historyHead = 0
    private(set) var lastRPM = Double.nan

    init(baseline: PowerplantBaseline = PowerplantBaseline()) {
        self.baseline = baseline
        assert(history.count == RoughnessMonitor.of)
        assert(RoughnessMonitor.need <= RoughnessMonitor.of)
    }

    /// The RPM the tracker should search around next (NaN after a gap, forcing re-acquisition).
    var trackingRPM: Double { lastRPM }

    /// Judge one window. `learn` adds it to the baseline when it was judged normal (or there is no
    /// baseline yet) — never while the score is elevated. `inGrace` suppresses judgement for expected
    /// roughness (carb-heat recovery, the first minutes after a mixture change).
    func update(_ r: EngineWindowResult, learn: Bool, inGrace: Bool = false) -> EngineSoundAssessment {
        let slew = lastRPM.isFinite && r.rpm.isFinite ? abs(r.rpm - lastRPM) / RoughnessMonitor.hopSeconds : 0
        lastRPM = r.rpm.isFinite ? r.rpm : .nan
        if let reason = gateReason(r, slew: slew, inGrace: inGrace) { clearHistory(); return .noAssessment(reason) }
        guard let z = baseline.score(r) else {
            clearHistory()
            if learn { baseline.learn(r) }
            return .noAssessment(.noBaseline)
        }
        let worst = max(z.zHOR, z.zFloor)
        push(worst > RoughnessMonitor.zAlert)
        if learn && worst <= RoughnessMonitor.zAlert && !anyFlagged { baseline.learn(r) }
        assert(historyCount <= RoughnessMonitor.of)
        return flaggedCount >= RoughnessMonitor.need ? .differsFromBaseline(z: worst) : .normal
    }

    private func gateReason(_ r: EngineWindowResult, slew: Double, inGrace: Bool) -> EngineSoundAssessment.Reason? {
        assert(slew >= 0 || slew.isNaN)
        if !r.isMeasured { return .notMeasured }
        if r.clipped { return .clipped }
        if r.confidence < RoughnessMonitor.minConfidence { return .lowConfidence }
        if slew > RoughnessMonitor.maxSlewRPMPerS { return .rpmChanging }
        if inGrace { return .grace }
        return nil
    }

    /// After a gap in the audio the old RPM no longer bounds the search: re-acquire from scratch,
    /// and do not judge the first window against a stale slew reference.
    func forgetTracking() {
        lastRPM = .nan
        clearHistory()
    }

    private func push(_ flag: Bool) {
        history[historyHead] = flag
        historyHead = (historyHead + 1) % RoughnessMonitor.of
        historyCount = min(historyCount + 1, RoughnessMonitor.of)
    }

    private func clearHistory() { historyCount = 0; historyHead = 0 }

    private var flaggedCount: Int {
        var n = 0
        for i in 0..<historyCount where history[i] { n += 1 }
        return n
    }

    /// Windows in the persistence history (0...`of`), for drawing it.
    var recentCount: Int { historyCount }

    /// The i-th most recent window's flag, oldest first (i in 0..<recentCount); nil out of range.
    func recentFlag(_ i: Int) -> Bool? {
        guard i >= 0, i < historyCount else { return nil }
        var idx = historyHead - historyCount + i
        if idx < 0 { idx += RoughnessMonitor.of }
        assert(idx >= 0 && idx < RoughnessMonitor.of)
        return history[idx]
    }

    /// Any of the recent windows was over the alert z: the listener stays on continuously until it clears.
    var anyFlagged: Bool { flaggedCount > 0 }
}
