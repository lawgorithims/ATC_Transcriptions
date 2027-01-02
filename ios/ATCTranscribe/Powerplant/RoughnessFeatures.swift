import Foundation

/// One analysis window's verdict inputs.
struct EngineWindowResult: Equatable {
    let rpm: Double
    let confidence: Double
    /// Mean, in dB, of each between-firing half-order line over the firing lines either side of it.
    /// A cylinder that is not pulling its share raises this. NaN when it could not be measured.
    /// LOCAL on purpose: see `RoughnessFeatures`.
    let horDB: Double
    /// Between-line spectral floor relative to the mean firing line. Random / intermittent misfire
    /// raises the floor rather than the lines.
    let floorDB: Double
    let clipped: Bool
    /// Mean power of the firing lines, dB. It says how loud the engine is, so only differences mean anything.
    var fireDB = Double.nan

    var isMeasured: Bool { rpm.isFinite && horDB.isFinite && floorDB.isFinite }
}

/// Half-order ratio and between-line floor at a tracked RPM. Port of `features` in
/// `python-legacy/powerplant/detector.py`.
///
/// The half-order ratio is LOCAL: each between-firing line against the mean of the firing lines
/// either side of it, averaged in dB. The first version summed all between lines over all firing
/// lines, and a cabin resonance then decided the answer: RPM moves different lines onto it, so a
/// healthy engine's ratio swung up to ~7.5 dB across a mag drop and could read as a fouled plug.
/// A resonance lifts a line and its neighbours together, so the local ratio cancels most of it
/// (evaluate.py: worst healthy mag-drop rise 7.5 → 4.7 dB; in-flight dead-cylinder z up on 4 of 5
/// engines).
///
/// CODING STANDARD: Power of Ten, as `EngineSpectrum`. The line mask is preallocated once.
final class RoughnessFeatures {
    let orders: EngineOrders
    private var mask = [Bool](repeating: true, count: PowerplantDSP.specCount)

    init(orders: EngineOrders) {
        self.orders = orders
        assert(mask.count == PowerplantDSP.specCount)
        assert(orders.fire > 0)
    }

    /// The features at `rpm`; all NaN when no firing line or floor bin is in band.
    func measure(_ power: UnsafeBufferPointer<Float>, rpm: Double) -> (horDB: Double, floorDB: Double, fireDB: Double) {
        guard power.count == PowerplantDSP.specCount, rpm.isFinite, rpm > 0 else { return (.nan, .nan, .nan) }
        for i in 0..<mask.count { mask[i] = true }
        let e = rpm / 60
        let tol = PowerplantDSP.lineTolOrder * e
        let lines = sumLines(power, crankHz: e, tol: tol)
        let floorMean = meanFloor(power)
        guard lines.nFire > 0, lines.nNon > 0, floorMean.isFinite else { return (.nan, .nan, .nan) }
        let eps = Double(PowerplantDSP.eps), fire = lines.fire / Double(lines.nFire) + eps
        let hor = lines.horSum / Double(lines.nNon)
        let lineBins = 2 * tol / PowerplantDSP.binHz + 1
        let floor = 10 * log10((floorMean * lineBins + eps) / fire)
        assert(hor.isFinite && floor.isFinite && fire > 0)
        return (hor, floor, 10 * log10(fire))
    }

    /// FFT bins within `tol` Hz of `f`, clamped to the spectrum. Shared with `EngineDisplayFrame`.
    static func binRange(_ f: Double, _ tol: Double) -> ClosedRange<Int>? {
        let a = max(Int(((f - tol) / PowerplantDSP.binHz).rounded(.down)), 0)
        let b = min(Int(((f + tol) / PowerplantDSP.binHz).rounded(.up)), PowerplantDSP.specCount - 1)
        return a <= b ? a...b : nil
    }

    /// Summed power of the line at `f` (±tol), or NaN when it falls outside the spectrum.
    static func linePower(_ power: UnsafeBufferPointer<Float>, _ f: Double, _ tol: Double) -> Double {
        guard let r = binRange(f, tol) else { return .nan }
        var p = 0.0
        for k in r { p += Double(power[k]) }
        assert(p >= 0)
        return p
    }

    /// Mean power of the firing lines either side of `order` (one side at the band edges); NaN when
    /// neither is in band.
    static func neighbourFiring(_ power: UnsafeBufferPointer<Float>, order: Double, crankHz e: Double,
                                tol: Double, fire: Double) -> Double {
        let lo = (order / fire).rounded(.down) * fire
        var sum = 0.0, n = 0
        for side in 0..<2 {
            let k = lo + Double(side) * fire
            guard k > 0 else { continue }
            let f = k * e
            guard f >= PowerplantDSP.fMin, f <= PowerplantDSP.fMax else { continue }
            let p = linePower(power, f, tol)
            if p.isFinite { sum += p; n += 1 }
        }
        assert(n <= 2)
        return n > 0 ? sum / Double(n) : .nan
    }

    /// Power on firing lines, and the summed local dB ratio of each non-firing, non-prop half-order
    /// line; masks every line's bins.
    private func sumLines(_ power: UnsafeBufferPointer<Float>, crankHz e: Double,
                          tol: Double) -> (fire: Double, horSum: Double, nNon: Int, nFire: Int) {
        var fire = 0.0, horSum = 0.0, nNon = 0, nFire = 0
        let eps = Double(PowerplantDSP.eps)
        let maxM = Int(2 * PowerplantDSP.maxOrder)
        for m in 1...maxM {
            let order = 0.5 * Double(m)
            let f = order * e
            if f > PowerplantDSP.fMax { break }
            guard let r = RoughnessFeatures.binRange(f, tol) else { continue }
            var lp = 0.0
            for k in r { mask[k] = false; lp += Double(power[k]) }
            if f < PowerplantDSP.fMin { continue }
            if orders.isFiringOrder(order) {
                fire += lp; nFire += 1
            } else if !orders.isPropOrder(order) {
                let ref = RoughnessFeatures.neighbourFiring(power, order: order, crankHz: e, tol: tol, fire: orders.fire)
                if ref.isFinite { horSum += 10 * log10((lp + eps) / (ref + eps)); nNon += 1 }
            }
        }
        assert(nFire <= maxM && nNon <= maxM)
        return (fire, horSum, nNon, nFire)
    }

    /// Mean power of the unmasked (between-line) bins inside the analysis band.
    private func meanFloor(_ power: UnsafeBufferPointer<Float>) -> Double {
        let lo = Int((PowerplantDSP.fMin / PowerplantDSP.binHz).rounded(.up))
        let hi = Int((PowerplantDSP.fMax / PowerplantDSP.binHz).rounded(.down))
        assert(lo > 0 && hi < PowerplantDSP.specCount)
        var sum = 0.0, n = 0
        for k in lo...hi where mask[k] { sum += Double(power[k]); n += 1 }
        return n > 0 ? sum / Double(n) : .nan
    }
}

/// Spectrum -> RPM -> features for one window. One instance per aircraft spec and analysis queue.
final class EngineAnalyzer {
    let orders: EngineOrders
    private let isTwin: Bool
    private let spectrum = EngineSpectrum()
    private let tracker: RPMTracker
    private let features: RoughnessFeatures

    init?(spec: PowerplantSpec) {
        guard let o = EngineOrders(spec) else { return nil }
        orders = o
        isTwin = spec.engineCount == 2
        tracker = RPMTracker(orders: o)
        features = RoughnessFeatures(orders: o)
        assert(tracker.orders == features.orders)
    }

    /// With a range to look in, RPM from the search over everything counts only when it fits better by this much
    /// (log10 units). An engine that turns slower than the range fits it about as well at 1.5 or 2 times its RPM,
    /// and a faster one at 2/3 or 3/4, but its own RPM fits clearly better. In 7,500 simulated run-ups
    /// (2026-12-30) 0.3% were misread this way, 0.4% with the range alone, and 1.2% without a range. The weak spot is
    /// a rare kind of engine: six cylinders, a 2:1 gearbox and 2 or 4 blades often fit 1.5 times their RPM clearly
    /// better, and about 7% of their healthy mag checks go wrong.
    static let clearlyBetter = 0.4
    /// Except at 2/3 of the RPM found in the range, where any lead will do. A slow engine often fits 1.5 times its
    /// RPM too, but in 31,000 simulated windows no run-up and no mag was ever taken for 2/3 of its own. Without
    /// this, 2% of the mags that drop by a third passed for ones with a small drop. With it, 0.2%.
    /// Not on a twin: its other engine idles at about 2/3 of run-up RPM. That one was taken for the mag, and hid
    /// 19 of 420 live ones.
    static let twoThirds = 0.64...0.70

    /// Analyse one 2 s, 4 kHz window. `clipped` comes from the capture side, which sees the raw
    /// samples before resampling smooths a clipped peak away. With a `band`, RPM is searched there and everywhere.
    /// The band wins, unless the other one fits clearly better: the throttle moved, or a mag drops very far.
    func analyze(_ window: UnsafeBufferPointer<Float>, previousRPM: Double,
                 band: ClosedRange<Double>? = nil, clipped: Bool) -> EngineWindowResult {
        let bad = EngineWindowResult(rpm: .nan, confidence: 0, horDB: .nan, floorDB: .nan, clipped: clipped)
        guard window.count == PowerplantDSP.windowLength, spectrum.analyze(window) else { return bad }
        let est = search(previousRPM: previousRPM, band: band)
        guard est.rpm.isFinite else { return bad }
        let f = spectrum.power.withUnsafeBufferPointer { features.measure($0, rpm: est.rpm) }
        assert(est.confidence.isFinite)
        return EngineWindowResult(rpm: est.rpm, confidence: est.confidence, horDB: f.horDB,
                                  floorDB: f.floorDB, clipped: clipped, fireDB: f.fireDB)
    }

    /// Take a window in, for the two searches below. False when it cannot be used.
    func load(_ window: UnsafeBufferPointer<Float>) -> Bool {
        assert(spectrum.power.count == PowerplantDSP.specCount)
        return window.count == PowerplantDSP.windowLength && spectrum.analyze(window)
    }

    /// The number of crank rates that `finder` needs room for.
    var rates: Int { tracker.scores.count }

    /// Tell `finder` how well each RPM of `band` fits the loaded window. False when it cannot be used.
    func rate(in band: ClosedRange<Double>, for finder: inout RPMFinder) -> Bool {
        assert(band.lowerBound > 0)
        guard let all = spectrum.logPower.withUnsafeBufferPointer({ tracker.fits($0, band: band) }) else { return false }
        return finder.add(tracker.scores, count: all.count, lowest: all.lowest)
    }

    /// RPM of the loaded window within a share of a known one.
    func find(near rpm: Double, within share: Double) -> RPMEstimate {
        assert(rpm > 0 && share > 0 && share < 0.2)
        return spectrum.logPower.withUnsafeBufferPointer {
            tracker.track($0, previousRPM: .nan, band: rpm * (1 - share)...rpm * (1 + share))
        }
    }

    private func search(previousRPM: Double, band: ClosedRange<Double>?) -> RPMEstimate {
        assert(spectrum.logPower.count == PowerplantDSP.specCount)
        return spectrum.logPower.withUnsafeBufferPointer {
            let found = tracker.track($0, previousRPM: previousRPM, band: band)
            guard band != nil else { return found }
            let anywhere = tracker.track($0, previousRPM: previousRPM)
            let isTwoThirds = !isTwin && EngineAnalyzer.twoThirds.contains(anywhere.rpm / found.rpm)
            let lead = isTwoThirds ? 0 : EngineAnalyzer.clearlyBetter
            return anywhere.confidence > found.confidence + lead ? anywhere : found
        }
    }

    /// Fill the display frame from the window just analysed (call right after `analyze`; the
    /// spectrum still holds that window). No allocation: the frame owns its buffers.
    func render(into frame: EngineDisplayFrame, result: EngineWindowResult) {
        assert(spectrum.power.count == PowerplantDSP.specCount)
        spectrum.power.withUnsafeBufferPointer {
            frame.update(power: $0, result: result, orders: orders)
        }
    }
}
