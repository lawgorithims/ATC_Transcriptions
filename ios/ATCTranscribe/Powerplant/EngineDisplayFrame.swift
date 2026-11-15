import Foundation

/// Everything the engine-sound screen draws, for the latest analysis window. The point of the
/// screen is that the pilot can see WHY the listener says what it says, so the frame carries the
/// detector's own inputs, not a summary of them:
///  - **Order comb.** The level of every half-order line (0.5…16 × crank speed), each tagged as a
///    firing line, a prop line or a between-firing line. Firing and prop lines are in dB relative to
///    the mean firing line; between-firing lines are in dB relative to the firing lines either side
///    of them, exactly as the detector measures them (see `RoughnessFeatures`).
///    A healthy engine is quiet in the between-firing slots; a cylinder not doing its share fills
///    them. Plotting by order rather than Hz keeps the picture still when RPM moves.
///  - **Normal band.** Where this engine's between-firing average normally sits at this RPM, from
///    the learned baseline (mean ± 2σ of the half-order ratio, which is that same average). NaN
///    until the baseline has enough windows near this RPM.
///  - **Spectrum and waterfall.** The sound as heard, 25–1000 Hz on a linear axis (engine
///    harmonics are evenly spaced in Hz), and the last 30 s of it as a waterfall.
///
/// The spectrum is drawn relative to a slowly decaying peak reference, so a louder cabin does not
/// wash the picture out and the waterfall stays comparable from row to row.
///
/// CODING STANDARD: Power of Ten. Every buffer is allocated in `init` and overwritten in place;
/// loops are bounded by `slots`, `columns` and the spectrum length.
final class EngineDisplayFrame {
    enum Kind: UInt8 { case firing, prop, between }

    static let slots = Int(2 * PowerplantDSP.maxOrder)        // orders 0.5 … 16
    static let columns = 240                                    // ~4 Hz per column
    static let rows = 60                                        // 30 s at 2 windows/s
    static let rangeDB: Float = 60
    static let refDecayDB: Float = 0.5                          // per window
    static let bandSigmas = 2.0

    private(set) var rpm = Double.nan
    private(set) var confidence = 0.0
    private(set) var clipped = false
    private(set) var horDB = Double.nan
    private(set) var floorDB = Double.nan
    private(set) var zHOR = Double.nan
    private(set) var zFloor = Double.nan
    private(set) var baselineWindows = 0
    /// Normal band of the between-firing average, dB re neighbouring firing lines (NaN: no baseline).
    private(set) var normalLowDB = Double.nan
    private(set) var normalHighDB = Double.nan
    /// The same band expressed as the noise floor's normal (dB re the mean firing line).
    private(set) var floorNormalHighDB = Double.nan
    /// How far this window's half-order ratio and floor sit from their learned means, dB (NaN: no baseline).
    private(set) var horDeltaDB = Double.nan
    /// The between-firing lines' average now: the half-order ratio itself, the quantity the normal
    /// band describes. Individual lines scatter around it; the band does not apply to them one by one.
    private(set) var betweenLevelDB = Double.nan
    private(set) var floorDeltaDB = Double.nan

    /// Order comb, index m-1 for order m/2. NaN when the line is outside 25–1000 Hz.
    private(set) var lineDB = [Double](repeating: .nan, count: EngineDisplayFrame.slots)
    private(set) var kinds = [Kind](repeating: .between, count: EngineDisplayFrame.slots)
    private var linePower = [Double](repeating: 0, count: EngineDisplayFrame.slots)

    /// Live spectrum, dB below the peak reference, -rangeDB…0.
    private(set) var spectrumDB = [Float](repeating: -EngineDisplayFrame.rangeDB, count: EngineDisplayFrame.columns)
    /// Waterfall rows (columns each), ring-ordered; `row(age:)` reads it newest first.
    private(set) var waterfall = [Float](repeating: -EngineDisplayFrame.rangeDB,
                                         count: EngineDisplayFrame.rows * EngineDisplayFrame.columns)
    private(set) var rowsFilled = 0
    private var head = 0
    private var refDB = -Float.infinity

    init() {
        assert(lineDB.count == EngineDisplayFrame.slots && kinds.count == EngineDisplayFrame.slots)
        assert(waterfall.count == EngineDisplayFrame.rows * EngineDisplayFrame.columns)
    }

    var hasLock: Bool { rpm.isFinite && confidence >= RoughnessMonitor.minConfidence }

    /// Start of waterfall row `age` (0 = newest) in `waterfall`, or nil when not yet filled.
    func rowStart(age: Int) -> Int? {
        guard age >= 0, age < rowsFilled else { return nil }
        var r = head - 1 - age
        if r < 0 { r += EngineDisplayFrame.rows }
        assert(r >= 0 && r < EngineDisplayFrame.rows)
        return r * EngineDisplayFrame.columns
    }

    /// Hz at the centre of spectrum column `c`.
    static func columnHz(_ c: Int) -> Double {
        let w = (PowerplantDSP.fMax - PowerplantDSP.fMin) / Double(columns)
        return PowerplantDSP.fMin + (Double(c) + 0.5) * w
    }

    func reset() {
        rpm = .nan; confidence = 0; clipped = false
        horDB = .nan; floorDB = .nan; zHOR = .nan; zFloor = .nan
        normalLowDB = .nan; normalHighDB = .nan; floorNormalHighDB = .nan; baselineWindows = 0
        horDeltaDB = .nan; floorDeltaDB = .nan; betweenLevelDB = .nan
        for i in 0..<EngineDisplayFrame.slots { lineDB[i] = .nan }
        rowsFilled = 0; head = 0; refDB = -.infinity
        assert(rowsFilled == 0)
    }

    // MARK: - Update (once per analysis window)

    func update(power: UnsafeBufferPointer<Float>, result r: EngineWindowResult,
                orders: EngineOrders, baseline: PowerplantBaseline) {
        guard power.count == PowerplantDSP.specCount else { return }
        rpm = r.rpm; confidence = r.confidence; clipped = r.clipped
        horDB = r.horDB; floorDB = r.floorDB
        let z = baseline.score(r)
        zHOR = z?.zHOR ?? .nan
        zFloor = z?.zFloor ?? .nan
        baselineWindows = r.rpm.isFinite ? baseline.windows(near: r.rpm) : 0
        fillComb(power, orders: orders)
        fillBand(baseline)
        fillSpectrum(power)
        assert(head >= 0 && head < EngineDisplayFrame.rows)
    }

    /// Firing and prop lines re the mean firing line; between lines re their neighbouring firing lines.
    private func fillComb(_ power: UnsafeBufferPointer<Float>, orders: EngineOrders) {
        var fireSum = 0.0, nFire = 0
        let e = rpm / 60
        for i in 0..<EngineDisplayFrame.slots {
            let order = 0.5 * Double(i + 1)
            kinds[i] = orders.isFiringOrder(order) ? .firing : (orders.isPropOrder(order) ? .prop : .between)
            linePower[i] = .nan
            let f = order * e
            guard e.isFinite, f >= PowerplantDSP.fMin, f <= PowerplantDSP.fMax,
                  let range = RoughnessFeatures.binRange(f, PowerplantDSP.lineTolOrder * e) else { continue }
            var p = 0.0
            for k in range { p += Double(power[k]) }
            linePower[i] = p
            if kinds[i] == .firing { fireSum += p; nFire += 1 }
        }
        let meanFire = nFire > 0 ? fireSum / Double(nFire) : .nan
        let eps = Double(PowerplantDSP.eps)
        for i in 0..<EngineDisplayFrame.slots {
            let ref = kinds[i] == .between ? neighbourFiring(i, fire: orders.fire) : meanFire
            lineDB[i] = linePower[i].isFinite && ref.isFinite ? 10 * log10((linePower[i] + eps) / (ref + eps)) : .nan
        }
        assert(nFire <= EngineDisplayFrame.slots)
    }

    /// Mean in-band power of the firing lines either side of slot `i` (the detector's reference).
    private func neighbourFiring(_ i: Int, fire: Double) -> Double {
        let order = 0.5 * Double(i + 1)
        let lo = (order / fire).rounded(.down) * fire
        var sum = 0.0, n = 0
        for side in 0..<2 {
            let k = lo + Double(side) * fire
            let slot = Int((2 * k).rounded()) - 1
            guard k > 0, slot >= 0, slot < EngineDisplayFrame.slots, linePower[slot].isFinite else { continue }
            sum += linePower[slot]; n += 1
        }
        assert(n <= 2)
        return n > 0 ? sum / Double(n) : .nan
    }

    /// The half-order ratio IS the between-firing average on the comb's scale, so the band is the
    /// baseline's mean ± 2σ as is.
    private func fillBand(_ baseline: PowerplantBaseline) {
        normalLowDB = .nan; normalHighDB = .nan; floorNormalHighDB = .nan
        horDeltaDB = .nan; floorDeltaDB = .nan
        betweenLevelDB = horDB
        guard rpm.isFinite, let n = baseline.normal(near: rpm) else { return }
        let hs = max(n.hor.std, PowerplantBaseline.minStdDB) * EngineDisplayFrame.bandSigmas
        let fs = max(n.floor.std, PowerplantBaseline.minStdDB) * EngineDisplayFrame.bandSigmas
        normalLowDB = n.hor.mean - hs
        normalHighDB = n.hor.mean + hs
        floorNormalHighDB = n.floor.mean + fs
        horDeltaDB = horDB - n.hor.mean
        floorDeltaDB = floorDB - n.floor.mean
        assert(normalLowDB <= normalHighDB)
    }

    /// Max-hold each column (so a line narrower than a column still shows), then write the row.
    private func fillSpectrum(_ power: UnsafeBufferPointer<Float>) {
        let cols = EngineDisplayFrame.columns
        let w = (PowerplantDSP.fMax - PowerplantDSP.fMin) / Double(cols)
        var frameMax = -Float.infinity
        for c in 0..<cols {
            let lo = Int(((PowerplantDSP.fMin + Double(c) * w) / PowerplantDSP.binHz).rounded(.down))
            let hi = min(Int(((PowerplantDSP.fMin + Double(c + 1) * w) / PowerplantDSP.binHz).rounded(.up)),
                         PowerplantDSP.specCount - 1)
            var m: Float = 0
            for k in lo...max(lo, hi) where power[k] > m { m = power[k] }
            spectrumDB[c] = 10 * log10(m + PowerplantDSP.eps)
            frameMax = max(frameMax, spectrumDB[c])
        }
        refDB = max(frameMax, refDB - EngineDisplayFrame.refDecayDB)
        let base = head * cols
        for c in 0..<cols {
            let v = min(0, max(-EngineDisplayFrame.rangeDB, spectrumDB[c] - refDB))
            spectrumDB[c] = v
            waterfall[base + c] = v
        }
        head = (head + 1) % EngineDisplayFrame.rows
        rowsFilled = min(rowsFilled + 1, EngineDisplayFrame.rows)
        assert(refDB.isFinite)
    }
}
