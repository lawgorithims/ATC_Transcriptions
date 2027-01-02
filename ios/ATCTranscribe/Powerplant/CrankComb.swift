import Accelerate
import Foundation

/// One number for each half order of the crank, 0.5 to 16.
typealias HalfOrders = SIMD32<Float>

/// How loud each half order is, and where in the crank's turn it peaks: the amplitude as a complex number.
struct CrankTones: Equatable {
    var re = HalfOrders.zero, im = HalfOrders.zero

    /// Twice the mean square of each tone.
    var power: HalfOrders { re * re + im * im }
}

/// The engine's tones, measured in step with the crank over 8 seconds.
///
/// `RoughnessFeatures` takes everything within 0.1 order of a tone from a 2 s spectrum: 8 Hz in cruise, and most of
/// that is noise. This follows the crank instead. The RPM of the windows gives its angle roughly, the phase of the
/// firing tones gives it exactly, and then each tone is averaged along that angle over the whole block. A tone that
/// turns with the crank stays; wind, voices and other machines do not keep in step and fade. What is left is 0.19 Hz of
/// noise, 16 dB less than from a spectrum, and the angle itself says how evenly the crank turns.
///
/// Between the half orders, at the odd quarter orders, a four-stroke engine has no tone at all. What is measured there
/// is the noise that is also in the tones beside it.
///
/// CODING STANDARD: Power of Ten, as `EngineSpectrum`. Every buffer is allocated once (1.7 MB), every loop has a fixed
/// bound. Not reentrant: one instance per analysis queue.
final class CrankComb {
    static let slots = 32                        // orders 0.5 ... 16
    static let length = 32_000                   // 8 s
    /// RPM of the windows, one every 0.5 s, the first at sample 0.
    static let trackLength = 18
    private static let part = 1_000              // a quarter second
    private static let parts = length / part
    private static let piece = 3 * part
    private static let maxFiringLines = 6
    private static let highestFollowed = 12.0
    /// The clearest firing tone must stand this far above the noise beside it (power). Otherwise there is nothing to follow.
    private static let minStanding = 2.0
    /// A tone this much weaker than the strongest (power, -35 dB) can be what half a second of that one spills into its neighbors. It would
    /// agree with it about everything, so it is no second tone.
    private static let spill = 3e-4

    let orders: EngineOrders
    /// Mean square of the sound a quarter order below each half order: noise only.
    private(set) var gaps = HalfOrders.zero
    private(set) var tones = CrankTones()
    /// The half orders inside 25 Hz to 1 kHz: 1, others 0.
    private(set) var inBand = HalfOrders.zero
    private(set) var rpm = Double.nan
    /// How well the phase of the clearest firing tone holds, 0 to 1.
    private(set) var lock = 0.0
    /// How much RPM moves from each quarter second to the next ones, as far as the firing tones agree on it, and what the noise alone would
    /// make of it. RPM. Not a number when only one tone can be followed: then nobody knows whether the crank wobbles or only that tone.
    private(set) var unevenness = Double.nan
    private(set) var unevennessNoise = 0.0

    private let hann: [Float]
    /// Weights of the three quarters of a second in which a phase is measured: the half second in the middle, all of it alike, or a bell. As much noise
    /// gets through the one as through the other. But the tone of a propeller behind a gearbox can lie 13 Hz beside the firing tone. Through the first it
    /// is only 27 dB weaker, and when it is loud it moves the phase as misses do. Through the bell it leaves nothing.
    private let flat: [Float], bell: [Float]
    private var isBell = false
    private var angle = [Double](repeating: 0, count: CrankComb.length)      // turns of the crank
    private var phases = [Float](repeating: 0, count: CrankComb.length)
    private var turnRe = [Float](repeating: 0, count: CrankComb.length)
    private var turnIm = [Float](repeating: 0, count: CrankComb.length)
    private var stepRe = [Float](repeating: 0, count: CrankComb.length)
    private var stepIm = [Float](repeating: 0, count: CrankComb.length)
    private var nextRe = [Float](repeating: 0, count: CrankComb.length)
    private var nextIm = [Float](repeating: 0, count: CrankComb.length)
    private var windowed = [Float](repeating: 0, count: CrankComb.length)
    private var mixedRe = [Float](repeating: 0, count: CrankComb.length)
    private var mixedIm = [Float](repeating: 0, count: CrankComb.length)
    private var lines = [Double](repeating: 0, count: CrankComb.maxFiringLines)
    private var loudness = [Double](repeating: 0, count: CrankComb.maxFiringLines)
    private var lineCount = 0
    private var lead = [Double](repeating: 0, count: CrankComb.parts)
    private var ownLead = [Double](repeating: 0, count: CrankComb.parts)
    /// Of each firing tone: its lead in turns of the crank, one row after the other, and its weight, 0 when it is lost in the noise.
    private var leads = [Double](repeating: 0, count: CrankComb.maxFiringLines * CrankComb.parts)
    private var weights = [Double](repeating: 0, count: CrankComb.maxFiringLines)
    /// Squares of the bends of the angle, the smallest first, and of each what the tones have in common.
    private var bends = [Double](repeating: 0, count: CrankComb.parts)
    private var shared = [Double](repeating: 0, count: CrankComb.parts)
    private var angleNoise = 0.0

    init(orders: EngineOrders) {
        self.orders = orders
        let n = Double(CrankComb.length)
        var w = [Float](repeating: 0, count: CrankComb.length)
        for i in 0..<CrankComb.length { w[i] = Float(0.5 - 0.5 * cos(2 * Double.pi * (Double(i) + 0.5) / n)) }
        hann = w
        var b = [Float](repeating: 0, count: CrankComb.piece)
        for i in 0..<CrankComb.piece { b[i] = Float((1 - cos(2 * Double.pi * (Double(i) + 0.5) / Double(CrankComb.piece))) / Double(CrankComb.piece)) }
        bell = b
        for i in 0..<CrankComb.piece { b[i] = i >= CrankComb.part / 2 && i < CrankComb.piece - CrankComb.part / 2 ? 1 : 0 }
        flat = b
        assert(CrankComb.parts * CrankComb.part == CrankComb.length)
        assert(orders.fire > 0)
    }

    /// Measure 8 s of 4 kHz sound. `track`: the RPM of its windows. `isBell`: see `bell`. False when no engine tone can be followed.
    func measure(_ x: UnsafeBufferPointer<Float>, track: [Double], isBell: Bool) -> Bool {
        guard x.count == CrankComb.length, track.count == CrankComb.trackLength,
              track.allSatisfy({ $0.isFinite && $0 > 0 }) else { return false }
        self.isBell = isBell
        turn(track)
        guard follow(x) else { return false }
        average(x)
        rpm = angle[CrankComb.length - 1] / Double(CrankComb.length - 1) * PowerplantDSP.sampleRate * 60
        measureUnevenness()
        assert(rpm.isFinite && rpm > 0)
        return true
    }

    // MARK: the crank's angle

    /// From the RPM of the windows, in a straight line from each to the next.
    private func turn(_ track: [Double]) {
        assert(track.count == CrankComb.trackLength)
        let every = Double(PowerplantDSP.hopLength)
        var a = 0.0
        for n in 0..<CrankComb.length {
            angle[n] = a
            let at = Double(n) / every, k = min(Int(at), CrankComb.trackLength - 2), s = min(at - Double(k), 1)
            a += (track[k] * (1 - s) + track[k + 1] * s) / 60 / PowerplantDSP.sampleRate
        }
        assert(a > 0)
    }

    private func isInBand(_ order: Double) -> Bool {
        let hz = order * angle[CrankComb.length - 1] / Double(CrankComb.length) * PowerplantDSP.sampleRate
        return hz >= PowerplantDSP.fMin && hz <= PowerplantDSP.fMax
    }

    /// The phases of the firing tones correct the angle: first the clearest one alone, then all of them together.
    private func follow(_ x: UnsafeBufferPointer<Float>) -> Bool {
        var best = 0.0, bestLine = 0.0
        lineCount = 0
        for k in 1...CrankComb.maxFiringLines {
            let o = Double(k) * orders.fire
            guard o <= CrankComb.highestFollowed, isInBand(o) else { continue }
            fillPhasor(o)
            let tone = halfSecondPower(x)
            fillPhasor(o + 0.25)
            let standing = tone / max(halfSecondPower(x), 1e-20)
            lines[lineCount] = o
            loudness[lineCount] = tone
            lineCount += 1
            if standing > best { best = standing; bestLine = o }
        }
        guard best > CrankComb.minStanding, lineCount > 0 else { return false }
        keepRealLines()
        shift(x, only: bestLine)
        shift(x, only: nil)
        assert(lineCount <= CrankComb.maxFiringLines)
        return angle[CrankComb.length - 1] > 0
    }

    /// Leaves out the tones that can be a spill of the strongest one.
    private func keepRealLines() {
        var loudest = 0.0, kept = 0
        for i in 0..<lineCount { loudest = max(loudest, loudness[i]) }
        for i in 0..<lineCount where loudness[i] > CrankComb.spill * loudest {
            lines[kept] = lines[i]
            kept += 1
        }
        assert(kept > 0 && kept <= lineCount)
        lineCount = kept
        assert(loudest > 0)
    }

    /// How far the firing tones (or `only` one of them) are ahead of the angle around each quarter second; the angle
    /// follows. Each tone counts by its order and by how far it stands above the noise beside it.
    private func shift(_ x: UnsafeBufferPointer<Float>, only: Double?) {
        for p in 0..<CrankComb.parts { lead[p] = 0 }
        var sum = 0.0
        lock = 0
        for i in 0..<CrankComb.maxFiringLines {
            weights[i] = i < lineCount && (only == nil || only == lines[i]) ? addLead(x, i, centered: only == nil) : 0
            sum += weights[i]
        }
        guard sum > 0 else { return }
        angleNoise = (1 / sum).squareRoot()
        for p in 0..<CrankComb.parts { lead[p] /= sum }
        let part = Double(CrankComb.part)
        for n in 0..<CrankComb.length {
            let at = Double(n - CrankComb.part / 2) / part
            let k = min(max(Int(at.rounded(.down)), 0), CrankComb.parts - 2), s = min(max(at - Double(k), 0), 1)
            angle[n] += lead[k] * (1 - s) + lead[k + 1] * s
        }
        assert(angleNoise.isFinite)
        assert(lock >= 0 && lock <= 1.001)
    }

    /// One tone's lead, added to `lead` with its weight, which is returned: 0 for a tone that is lost in the noise.
    private func addLead(_ x: UnsafeBufferPointer<Float>, _ i: Int, centered: Bool) -> Double {
        let o = lines[i]
        fillPhasor(o + 0.25)
        mix(x)
        var noise = 1e-20
        for p in 0..<CrankComb.parts { let z = around(p); noise += (z.re * z.re + z.im * z.im) / Double(CrankComb.parts) }
        fillPhasor(o)
        mix(x)
        var last = 0.0, re = 0.0, im = 0.0, size = 0.0, mean = 0.0, middle = 0.0
        for p in 0..<CrankComb.parts {
            let z = around(p), phase = atan2(z.im, z.re) / (2 * .pi), power = z.re * z.re + z.im * z.im
            re += z.re; im += z.im; size += power.squareRoot(); mean += power / Double(CrankComb.parts)
            last = p == 0 ? phase : last + (phase - last - (phase - last).rounded())
            ownLead[p] = last
            middle += last / Double(CrankComb.parts)
        }
        let signal = max(0, mean - noise)
        guard signal > noise else { return 0 }
        // One over the variance of its phase, in turns of the crank: noise / (2 signal) / (2 pi order)^2.
        let w = signal / noise * 2 * (2 * .pi * o) * (2 * .pi * o)
        for p in 0..<CrankComb.parts {
            let own = (ownLead[p] - (centered ? middle : 0)) / o
            leads[i * CrankComb.parts + p] = own
            lead[p] += w * own
        }
        lock = max(lock, min(1, (re * re + im * im).squareRoot() / max(size, 1e-20)))
        assert(w > 0 && w.isFinite)
        return w
    }

    // MARK: tones along the angle

    /// The unit phasor of `order` at every sample.
    private func fillPhasor(_ order: Double) {
        assert(order > 0)
        for n in 0..<CrankComb.length {
            let t = angle[n] * order
            phases[n] = Float(-2 * Double.pi * (t - t.rounded(.down)))
        }
        var c = Int32(CrankComb.length)
        vvsincosf(&turnIm, &turnRe, phases, &c)
        assert(c == Int32(CrankComb.length))
    }

    /// The sound against the loaded phasor, over `count` samples from `from`.
    private func product(_ x: UnsafeBufferPointer<Float>, from: Int, count: Int) -> (re: Double, im: Double) {
        assert(from >= 0 && count > 0 && from + count <= CrankComb.length)
        var a: Float = 0, b: Float = 0
        guard let base = x.baseAddress else { return (0, 0) }
        turnRe.withUnsafeBufferPointer { p in if let q = p.baseAddress { vDSP_dotpr(base + from, 1, q + from, 1, &a, vDSP_Length(count)) } }
        turnIm.withUnsafeBufferPointer { p in if let q = p.baseAddress { vDSP_dotpr(base + from, 1, q + from, 1, &b, vDSP_Length(count)) } }
        return (Double(a), Double(b))
    }

    /// The sound times the loaded phasor, sample by sample, for `around`.
    private func mix(_ x: UnsafeBufferPointer<Float>) {
        let n = vDSP_Length(CrankComb.length)
        guard let base = x.baseAddress else { return }
        vDSP_vmul(base, 1, turnRe, 1, &mixedRe, 1, n)
        vDSP_vmul(base, 1, turnIm, 1, &mixedIm, 1, n)
        assert(x.count == CrankComb.length && mixedRe.count == mixedIm.count)
    }

    /// The tone around quarter second `p`, from what was mixed: that quarter and the two beside it, as far as there are any.
    private func around(_ p: Int) -> (re: Double, im: Double) {
        let from = (p - 1) * CrankComb.part, skip = max(0, -from), count = min(CrankComb.length - from, CrankComb.piece) - skip
        assert(p >= 0 && count > CrankComb.part)
        var a: Float = 0, b: Float = 0, whole: Float = 0
        (isBell ? bell : flat).withUnsafeBufferPointer { w in
            guard let w = w.baseAddress else { return }
            vDSP_sve(w + skip, 1, &whole, vDSP_Length(count))
            mixedRe.withUnsafeBufferPointer { m in if let m = m.baseAddress { vDSP_dotpr(m + from + skip, 1, w + skip, 1, &a, vDSP_Length(count)) } }
            mixedIm.withUnsafeBufferPointer { m in if let m = m.baseAddress { vDSP_dotpr(m + from + skip, 1, w + skip, 1, &b, vDSP_Length(count)) } }
        }
        assert(whole > 0)
        return (Double(a / whole), Double(b / whole))
    }

    /// Power of the loaded phasor in half-second pieces, whatever its phase does from one to the next.
    private func halfSecondPower(_ x: UnsafeBufferPointer<Float>) -> Double {
        var sum = 0.0
        for p in 0..<CrankComb.parts / 2 {
            let z = product(x, from: p * 2 * CrankComb.part, count: 2 * CrankComb.part)
            sum += z.re * z.re + z.im * z.im
        }
        assert(sum >= 0)
        return sum
    }

    /// Every half and quarter order, averaged along the crank's angle over the whole block.
    private func average(_ x: UnsafeBufferPointer<Float>) {
        let n = vDSP_Length(CrankComb.length)
        guard let base = x.baseAddress else { return }
        vDSP_vmul(base, 1, hann, 1, &windowed, 1, n)
        fillPhasor(0.25)
        // Number by number: after `stepRe = turnRe` both share their storage, and the next write would make a new one.
        for i in 0..<CrankComb.length { stepRe[i] = turnRe[i]; stepIm[i] = turnIm[i] }
        let scale = 4 / Double(CrankComb.length)            // amplitude of a tone, with the window's mean of 1/2
        for q in 1...2 * CrankComb.slots {
            var a: Float = 0, b: Float = 0
            vDSP_dotpr(windowed, 1, turnRe, 1, &a, n)
            vDSP_dotpr(windowed, 1, turnIm, 1, &b, n)
            let re = Double(a) * scale, im = Double(b) * scale, i = (q - 1) / 2, isInside = isInBand(Double(q) / 4)
            if q % 2 == 0 {
                tones.re[i] = isInside ? Float(re) : 0
                tones.im[i] = isInside ? Float(im) : 0
                inBand[i] = isInside ? 1 : 0
            } else {
                gaps[i] = isInside ? Float((re * re + im * im) / 2) : .nan
            }
            if q < 2 * CrankComb.slots { nextQuarterOrder(n) }
        }
        assert(tones.re[0].isFinite && tones.im[CrankComb.slots - 1].isFinite)
    }

    /// The loaded phasor times the one of a quarter order: 64 sines from one.
    private func nextQuarterOrder(_ n: vDSP_Length) {
        assert(turnRe.count == Int(n) && nextRe.count == Int(n))
        turnRe.withUnsafeMutableBufferPointer { tr in turnIm.withUnsafeMutableBufferPointer { ti in
            stepRe.withUnsafeMutableBufferPointer { sr in stepIm.withUnsafeMutableBufferPointer { si in
                nextRe.withUnsafeMutableBufferPointer { nr in nextIm.withUnsafeMutableBufferPointer { ni in
                    guard let tr = tr.baseAddress, let ti = ti.baseAddress, let sr = sr.baseAddress, let si = si.baseAddress,
                          let nr = nr.baseAddress, let ni = ni.baseAddress else { return }
                    var a = DSPSplitComplex(realp: tr, imagp: ti), b = DSPSplitComplex(realp: sr, imagp: si)
                    var c = DSPSplitComplex(realp: nr, imagp: ni)
                    vDSP_zvmul(&a, 1, &b, 1, &c, 1, n, 1)
                } }
            } }
        } }
        swap(&turnRe, &nextRe)
        swap(&turnIm, &nextIm)
        assert(turnIm.count == Int(n))
    }

    // MARK: how evenly it turns

    /// RPM of each quarter second against the mean of the two beside it. A cylinder that misses now and then makes it jump.
    /// The four largest are left out: one move of the throttle is not a rhythm.
    ///
    /// When the crank jumps, every firing tone jumps with it. When the propeller's sound or the wind moves one tone, the others do not
    /// follow. So only that part counts on which the tones agree: the mean product of the jumps of any two of them. The angle follows the clearest
    /// tone first, and so the others agree with a part of what that one does alone: four to six tenths of it still count.
    ///
    /// One sound gets through: a hum as loud as the clearest tone and less than about 1.5 Hz beside it. The two beat, and each beat can move
    /// the angle by a whole distance between two beats of the engine, which no other firing tone contradicts.
    private func measureUnevenness() {
        let quarters = CrankComb.parts - 1, count = quarters - 2, leftOut = 4
        let toRPM = PowerplantDSP.sampleRate * 60 / Double(CrankComb.part)
        assert(count > leftOut)
        for p in 1..<quarters - 1 {
            let before = angle[p * CrankComb.part] - angle[(p - 1) * CrankComb.part]
            let here = angle[(p + 1) * CrankComb.part] - angle[p * CrankComb.part]
            let after = angle[(p + 2) * CrankComb.part] - angle[(p + 1) * CrankComb.part]
            let bend = (here - (before + after) / 2) * toRPM, square = bend * bend, common = sharedSquare(bend, at: p)
            var at = p - 1
            while at > 0 && bends[at - 1] > square {                                            // kept in order as they come
                bends[at] = bends[at - 1]; shared[at] = shared[at - 1]; at -= 1
            }
            bends[at] = square
            shared[at] = common
        }
        var all = 0.0, common = 0.0
        for i in 0..<count - leftOut { all += bends[i]; common += shared[i] }
        // 1.5: the variance of a value minus the mean of two. 1.34: what leaving out four takes from a bell curve's spread.
        let toSquare = 1.34 * 1.34 / 1.5 / Double(count - leftOut)
        unevennessNoise = toRPM * 0.913 * angleNoise        // half-second pieces overlap, so less than the square root of 2
        // The noise's share is taken out, but never more than nine tenths of what was measured.
        let square = all * toSquare, own = max(square - unevennessNoise * unevennessNoise, 0.01 * square), agreed = common * toSquare
        // `min` would drop a value that is not a number, and with it that there was no second tone.
        unevenness = agreed.isFinite ? max(min(own, agreed), 0).squareRoot() : .nan
        assert(unevennessNoise.isFinite && !(unevenness < 0))
    }

    /// The mean product of the jumps of every two firing tones around quarter second `p`, where the angle itself jumps by `bend` RPM. Each
    /// pair counts by both weights. Not a number when there is no second tone.
    private func sharedSquare(_ bend: Double, at p: Int) -> Double {
        assert(p > 0 && p + 2 < CrankComb.parts + 1)
        let toRPM = PowerplantDSP.sampleRate * 60 / Double(CrankComb.part)
        var sum = 0.0, squares = 0.0, own = 0.0
        for i in 0..<lineCount where weights[i] > 0 {
            let w = weights[i], here = offAngle(i, p + 1) - offAngle(i, p)
            let beside = (offAngle(i, p) - offAngle(i, p - 1) + offAngle(i, p + 2) - offAngle(i, p + 1)) / 2
            let jump = bend + (here - beside) * toRPM
            sum += w
            squares += w * w
            own += w * w * jump * jump
        }
        let pairs = sum * sum - squares
        assert(pairs >= -1e-9 * squares)
        return pairs > 1e-9 * squares ? (sum * sum * bend * bend - own) / pairs : .nan
    }

    /// How far tone `i` is ahead of the angle at quarter second `p`, in turns of the crank. Leads are known in the middle of each quarter.
    private func offAngle(_ i: Int, _ p: Int) -> Double {
        let left = max(p - 1, 0), right = min(p, CrankComb.parts - 1), row = i * CrankComb.parts
        assert(left <= right && row + right < leads.count)
        return (leads[row + left] - lead[left] + leads[row + right] - lead[right]) / 2
    }
}
