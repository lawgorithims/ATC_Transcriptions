import Foundation

/// How a look compares with earlier ones of the same engine. Everything is measured in cylinders: the part that one cylinder has
/// in the beat (`HalfOrderMap.cylinder`). One that stops changes every line between the beats by about 1, whatever the airplane, the
/// place of the device or the cabin. No limit here is a level in dB.
///
/// Two questions, each answered with a likelihood ratio over the lines, added up (natural logarithm, so 10 is 22,000 to 1):
///  - `louder`: are the lines between the beats louder than they were? Strength only.
///  - `changed`: did they change at all, in strength or in the place in the turn where they peak? The firing lines are the
///    control: when their own pattern changed too, the sound comes from another place, and that is not the engine.
///
/// CODING STANDARD: Power of Ten. Value types of a fixed size; loops over 32 lines and at most 12 looks. The tables are made once.
struct LookCompare {
    /// What the comparisons found.
    struct Change: Equatable {
        /// How much likelier than chance, as a natural logarithm.
        var score = -Double.infinity
        /// Size of the change (`changed`) or of what is there now (`louder`), in cylinders.
        var size = 0.0
        /// The lines before, in cylinders.
        var before = 0.0
        /// Lines that clearly changed, and share of the lines that rose: of all, and of those below order 3.75.
        var lines = 0
        var rose = 0.0
        var lowRose = 0.0
        /// Lines compared.
        var count = 0
        /// What the lines at half orders say by themselves, and those at whole ones: parts of the score, infinite where there are no such lines.
        /// A cylinder fires in every second turn, so it fills both kinds. What is hit once a turn, such as a loose part that rattles, leaves
        /// the half orders as they were. Louder exhausts on one side leave the whole ones, and so does one of two carburetors.
        var atHalves = Double.infinity, atWholes = Double.infinity
        /// Share of the firing lines that changed, now and usually. Amplitude, 0 to 1.
        var elsewhere = 0.0
        var usually = 0.0
        /// Share of single looks that show the same change as their mean.
        var agree = 0.0
        /// Firing lines now against before, dB.
        var levelDB = 0.0
    }

    /// What the lines say, added up for the two kinds of them.
    private struct Votes {
        var atHalves = 0.0, atWholes = 0.0, halves = 0, wholes = 0
        var sum: Double { atHalves + atWholes }

        mutating func add(_ vote: Float, at slot: Int) {
            if HalfOrderMap.isHalf(slot) { atHalves += Double(vote); halves += 1 } else { atWholes += Double(vote); wholes += 1 }
        }

        func put(into change: inout Change) {
            change.score = sum
            change.atHalves = halves > 0 ? atHalves : .infinity
            change.atWholes = wholes > 0 ? atWholes : .infinity
        }
    }

    /// Earlier looks, turned onto each other, and their mean.
    struct Reference {
        static let capacity = 12
        fileprivate(set) var tones = [CrankTones](repeating: CrankTones(), count: Reference.capacity)
        fileprivate(set) var count = 0
        fileprivate(set) var mean = CrankTones()
        fileprivate(set) var rpm = 0.0
        fileprivate(set) var newest = -Double.infinity

        /// Empty again, with the same storage.
        mutating func startOver() {
            count = 0
            mean = CrankTones()
            rpm = 0
            newest = -.infinity
            assert(tones.count == Reference.capacity)
        }
    }

    private static let steps = 96                   // places in a beat that are tried
    private static let highestControl = 12.0        // orders of the firing lines that are the control
    private static let highest = 8.0                // and of the lines between
    private static let highestLouder = 6.0
    /// Sizes of a change that are tried, in cylinders squared: about three quarters of a cylinder, a half and a quarter.
    private static let sizes: [Float] = [0.6, 0.2, 0.07]
    private static let louderSizes: [Float] = [0.7, 0.35, 0.15]
    private static let maxVote: Float = 12
    private static let maxLouderVote: Float = 9
    /// What any line does without a reason, in cylinders squared.
    private static let restless: Float = 0.12 * 0.12

    let map: HalfOrderMap
    private var stepCos = [Float](repeating: 0, count: LookCompare.steps)
    private var stepSin = [Float](repeating: 0, count: LookCompare.steps)
    private var beatCos: [Float]
    private var beatSin: [Float]

    init(map: HalfOrderMap) {
        self.map = map
        beatCos = [Float](repeating: 0, count: map.beats)
        beatSin = [Float](repeating: 0, count: map.beats)
        for j in 0..<LookCompare.steps {
            let a = 2 * Double.pi * Double(j) / Double(LookCompare.steps)
            stepCos[j] = Float(cos(a)); stepSin[j] = Float(sin(a))
        }
        for j in 0..<map.beats {
            let a = 2 * Double.pi * Double(j) / Double(map.beats)
            beatCos[j] = Float(cos(a)); beatSin[j] = Float(sin(a))
        }
        assert(stepCos[0] == 1 && beatCos[0] == 1)
        assert(beatCos.count == map.beats)
    }

    // MARK: turning looks onto each other

    /// `a` turned so that it fits `r` best. The firing lines say where in a beat it is, the lines between then say which beat.
    func aligned(_ a: CrankTones, to r: CrankTones) -> CrankTones {
        let re = r.re * a.re + r.im * a.im, im = r.re * a.im - r.im * a.re        // conj(r) a
        let sizeA = a.power, sizeR = r.power
        var weight = HalfOrders.zero
        for i in 0..<CrankComb.slots where map.isFiring[i] && sizeA[i] > 0 && sizeR[i] > 0 {
            weight[i] = min(sizeA[i], sizeR[i]).squareRoot() / max((sizeA[i] * sizeR[i]).squareRoot(), 1e-20)
        }
        var best = -Float.infinity, step = 0
        for j in 0..<LookCompare.steps {
            var sum: Float = 0
            for m in 1...CrankComb.slots where m * map.beats <= CrankComb.slots {
                let i = m * map.beats - 1, t = j * m % LookCompare.steps
                sum += (stepCos[t] * re[i] + stepSin[t] * im[i]) * weight[i]
            }
            if sum > best { best = sum; step = j }
        }
        let inBeat = Double(step) / Double(LookCompare.steps) / map.orders.fire
        let turned = LookCompare.turned(CrankTones(re: re, im: im), by: inBeat)
        best = -.infinity
        var beat = 0
        for j in 0..<map.beats {
            var sum: Float = 0
            for i in 0..<Int(2 * LookCompare.highest) where !map.isFiring[i] {
                let t = j * (i + 1) % map.beats
                sum += beatCos[t] * turned.re[i] + beatSin[t] * turned.im[i]
            }
            if sum > best { best = sum; beat = j }
        }
        assert(step < LookCompare.steps && beat < map.beats)
        return LookCompare.turned(a, by: inBeat + Double(beat) / map.orders.fire)
    }

    /// Every tone, `turns` of the crank earlier.
    private static func turned(_ a: CrankTones, by turns: Double) -> CrankTones {
        assert(turns.isFinite)
        var out = CrankTones()
        for i in 0..<CrankComb.slots {
            let t = turns * HalfOrderMap.order(i), angle = -2 * Double.pi * (t - t.rounded(.down))
            let c = Float(cos(angle)), s = Float(sin(angle))
            out.re[i] = a.re[i] * c - a.im[i] * s
            out.im[i] = a.re[i] * s + a.im[i] * c
        }
        return out
    }

    /// Put one more earlier look onto the others.
    func add(_ look: EngineLook, to r: inout Reference) {
        guard r.count < Reference.capacity, look.isHeard else { return }
        let n = Float(max(r.count, 1))
        let own = r.count == 0 ? look.tones : aligned(look.tones, to: CrankTones(re: r.mean.re / n, im: r.mean.im / n))
        r.tones[r.count] = own
        r.mean.re += own.re             // the sum until `finish`
        r.mean.im += own.im
        r.rpm += look.rpm
        r.newest = max(r.newest, look.time)
        r.count += 1
        assert(r.count <= Reference.capacity)
    }

    func finish(_ r: inout Reference) {
        guard r.count > 0 else { return }
        r.mean.re /= Float(r.count)
        r.mean.im /= Float(r.count)
        r.rpm /= Double(r.count)
        assert(r.rpm > 0)
    }

    // MARK: did the lines between change?

    /// `now`, the mean of the looks in `singles`, or the one look itself, against the reference. All tones are already turned onto it.
    func changed(_ now: CrankTones, noise: HalfOrders, inBand: HalfOrders, from singles: ArraySlice<CrankTones>,
                 against r: Reference, rpm: Double, time: Double) -> Change {
        var out = Change()
        guard r.count > 1, singles.count > 0 else { return out }
        let m = Float(singles.count), refs = Float(r.count), usual = usualShare(r, inBand), share = controlShare(now, r.mean, inBand)
        out.elsewhere = Double(share).squareRoot()
        out.usually = Double(usual).squareRoot()
        let place = LookCompare.placeVariance(share: share, usual: usual, rpmChange: abs(r.rpm / rpm - 1), age: time - r.newest)
        let beat = (now.power + r.mean.power) * 0.5
        var x2 = HalfOrders.zero, s2 = HalfOrders(repeating: .infinity), old = HalfOrders.zero, quiet = HalfOrders.zero, unit = HalfOrders.zero
        for i in 0..<Int(2 * LookCompare.highest) where map.isBetween[i] && inBand[i] > 0 {
            let u = map.cylinder(beat, inBand, at: i)
            guard u > 0 else { continue }
            let dr = now.re[i] - r.mean.re[i], di = now.im[i] - r.mean.im[i], n = 2 * noise[i] / u
            var scatter: Float = 0
            for k in 0..<r.count {
                let a = r.tones[k].re[i] - r.mean.re[i], b = r.tones[k].im[i] - r.mean.im[i]
                scatter += a * a + b * b
            }
            scatter = max(scatter / (refs - 1) / u - n * m, 0)
            x2[i] = (dr * dr + di * di) / u
            old[i] = (r.mean.re[i] * r.mean.re[i] + r.mean.im[i] * r.mean.im[i]) / u
            quiet[i] = n
            unit[i] = u
            // Its own scatter so far, together with what the usual change of the firing lines lets expect (as 5 looks' worth).
            let expected = 5 * max(usual, 0.01) * LookCompare.placeGain * old[i]
            s2[i] = LookCompare.restless + n + n * m / refs + (1 + 1 / refs) * (expected + (refs - 1) * scatter) / (4 + refs) + place * old[i]
            out.count += 1
        }
        guard out.count >= 2 else { return out }
        weigh(&out, x2: x2, s2: s2, old: old, quiet: quiet)
        out.agree = agreement(singles, now, r.mean, unit: unit, x2: x2, s2: s2)
        return out
    }

    /// A line between moves this much more than the firing lines do, for the same change of place. Power.
    private static let placeGain: Float = 1.6 * 1.6

    /// Variance of a line, for each of its own power, that does not come from the engine: the place of the sound, the RPM, the time.
    private static func placeVariance(share: Float, usual: Float, rpmChange: Double, age: Double) -> Float {
        let byRPM = Float(40 * rpmChange), drift = Float(0.35 * (1 - exp(-max(age, 0) / 100)))
        assert(byRPM >= 0 && drift >= 0)
        return 0.15 + max(share - usual, 0) * placeGain + byRPM * byRPM + drift * drift * placeGain
    }

    /// Share of the firing lines' power that no common gain or turn explains.
    private func controlShare(_ a: CrankTones, _ r: CrankTones, _ inBand: HalfOrders) -> Float {
        var re: Float = 0, im: Float = 0, size: Float = 0
        let n = Int(2 * LookCompare.highestControl), known = r.power * inBand
        for i in 0..<n where map.isFiring[i] && known[i] > 0 {
            re += r.re[i] * a.re[i] + r.im[i] * a.im[i]
            im += r.re[i] * a.im[i] - r.im[i] * a.re[i]
            size += known[i]
        }
        guard size > 0 else { return 1 }
        re /= size; im /= size
        var left: Float = 0, all: Float = 1e-20
        for i in 0..<n where map.isFiring[i] && known[i] > 0 {
            let a0 = a.re[i] - (re * r.re[i] - im * r.im[i]), a1 = a.im[i] - (re * r.im[i] + im * r.re[i])
            left += a0 * a0 + a1 * a1
            all += a.re[i] * a.re[i] + a.im[i] * a.im[i]
        }
        assert(left >= 0)
        return left / all
    }

    /// The same for the reference's own looks: the middle one of them.
    private func usualShare(_ r: Reference, _ inBand: HalfOrders) -> Float {
        assert(r.count > 1 && r.count <= Reference.capacity)
        var sorted = SIMD16<Float>(repeating: 0)
        for k in 0..<r.count {
            let v = controlShare(r.tones[k], r.mean, inBand)
            var at = k
            while at > 0 && sorted[at - 1] > v { sorted[at] = sorted[at - 1]; at -= 1 }
            sorted[at] = v
        }
        let middle = (sorted[(r.count - 1) / 2] + sorted[r.count / 2]) / 2
        return middle * Float(r.count) / Float(r.count - 1)         // its mean is closer to it than a new look would be
    }

    /// Add the lines' votes up. Each says how much likelier its change is with a fault of one size than without one; the size is
    /// the one that fits all of them best.
    private func weigh(_ out: inout Change, x2: HalfOrders, s2: HalfOrders, old: HalfOrders, quiet: HalfOrders) {
        for v in LookCompare.sizes {
            var votes = Votes()
            for i in 0..<CrankComb.slots where s2[i].isFinite {
                votes.add(min(x2[i] / s2[i], LookCompare.maxVote) * v / (s2[i] + v) - log1p(v / s2[i]), at: i)
            }
            guard votes.sum > out.score else { continue }
            votes.put(into: &out)
        }
        var weights: Float = 0, size: Float = 0, before: Float = 0
        for i in 0..<CrankComb.slots where s2[i].isFinite {
            let w = 1 / s2[i]
            weights += w
            size += w * (x2[i] - quiet[i])
            before += w * old[i]
            if x2[i] > 3 * s2[i] { out.lines += 1 }
        }
        assert(weights > 0)
        out.size = Double(max(size / weights, 0)).squareRoot()
        out.before = Double(before / weights).squareRoot()
        assert(out.score.isFinite)
    }

    /// Share of the single looks that show at least half of their mean's change by themselves.
    private func agreement(_ singles: ArraySlice<CrankTones>, _ now: CrankTones, _ r: CrankTones, unit: HalfOrders,
                           x2: HalfOrders, s2: HalfOrders) -> Double {
        var all: Float = 1e-12, yes = 0.0
        for i in 0..<CrankComb.slots where s2[i].isFinite { all += x2[i] / s2[i] }
        for a in singles {
            var sum: Float = 0
            for i in 0..<CrankComb.slots where s2[i].isFinite {
                sum += ((now.re[i] - r.re[i]) * (a.re[i] - r.re[i]) + (now.im[i] - r.im[i]) * (a.im[i] - r.im[i])) / unit[i] / s2[i]
            }
            if sum / all > 0.5 { yes += 1 }
        }
        assert(singles.count > 0)
        assert(yes <= Double(singles.count))
        return yes / Double(singles.count)
    }

    // MARK: are the lines between louder?

    /// The lines up to order 6, each against its own strength before. `slack`: how far a line may rise for no reason, as a multiple
    /// of that. More after RPM has changed, because every RPM rings the cabin in another way.
    func louder(_ now: LookMean, than before: LookMean, slack: Float) -> Change {
        var out = Change()
        guard now.count > 0, before.count > 0 else { return out }
        let inBand = now.inBand * before.inBand
        var x = HalfOrders.zero, s2 = HalfOrders(repeating: .infinity), size: Float = 0, old: Float = 0
        for i in 0..<Int(2 * LookCompare.highestLouder) where map.isBetween[i] && inBand[i] > 0 {
            let u1 = map.cylinder(now.power, now.inBand, at: i), u0 = map.cylinder(before.power, before.inBand, at: i)
            guard u1 > 0, u0 > 0 else { continue }
            let noise = now.noise[i] / u1, was = max((before.power[i] - before.noise[i]) / u0, 0)
            x[i] = now.power[i] / u1
            s2[i] = LookCompare.restless + noise + slack * was
            size += max(x[i] - noise, 0)
            old += was
            out.count += 1
        }
        guard out.count >= 3 else { return out }
        rise(&out, x: x, s2: s2)
        out.size = Double(size / Float(out.count)).squareRoot()
        out.before = Double(old / Float(out.count)).squareRoot()
        out.levelDB = now.levelDB - before.levelDB
        assert(out.score.isFinite)
        return out
    }

    private func rise(_ out: inout Change, x: HalfOrders, s2: HalfOrders) {
        for v in LookCompare.louderSizes {
            var votes = Votes(), rose = 0.0, low = 0.0, lowRose = 0.0
            for i in 0..<CrankComb.slots where s2[i].isFinite {
                let vote = min(x[i] / s2[i], LookCompare.maxLouderVote) * v / (s2[i] + v) - log1p(v / s2[i])
                votes.add(vote, at: i)
                if vote > 0.3 { rose += 1 }
                if HalfOrderMap.order(i) <= 3.6 { low += 1; if vote > 0.3 { lowRose += 1 } }
            }
            guard votes.sum > out.score else { continue }
            votes.put(into: &out)
            out.rose = rose / Double(max(out.count, 1))
            out.lowRose = low > 0 ? lowRose / low : 0
        }
        assert(out.rose <= 1 && out.lowRose <= 1)
        assert(out.count >= 3)
    }
}
