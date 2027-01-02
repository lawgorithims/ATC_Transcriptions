import Foundation

/// What each half order is for one engine: the beat of its cylinders, the propeller, or neither. A healthy engine is quiet in
/// the last kind, and a cylinder that does not pull its share fills them.
struct HalfOrderMap {
    let orders: EngineOrders
    /// Firings in two turns of the crank: the number of cylinders of a four-stroke engine.
    let beats: Int
    private(set) var isFiring = [Bool](repeating: false, count: CrankComb.slots)
    private(set) var isBetween = [Bool](repeating: false, count: CrankComb.slots)
    /// Slots of the firing lines next below and above; -1 where there is none.
    private var below = [Int](repeating: -1, count: CrankComb.slots)
    private var above = [Int](repeating: -1, count: CrankComb.slots)

    static func order(_ slot: Int) -> Double { Double(slot + 1) / 2 }
    static func isHalf(_ slot: Int) -> Bool { slot % 2 == 0 }

    init(orders: EngineOrders) {
        self.orders = orders
        beats = Int((2 * orders.fire).rounded())
        for i in 0..<CrankComb.slots {
            isFiring[i] = orders.isFiringOrder(HalfOrderMap.order(i))
            isBetween[i] = !isFiring[i] && !orders.isPropOrder(HalfOrderMap.order(i))
            let lower = (i + 1) / beats * beats - 1, upper = ((i + 1) / beats + 1) * beats - 1
            below[i] = lower >= 0 ? lower : -1
            above[i] = upper < CrankComb.slots ? upper : -1
        }
        assert(beats >= 2 && isFiring[beats - 1])
        assert(!isBetween[beats - 1])
    }

    /// Everything about a look that follows from its tones and their noise: the power of each line, the level of the beat, and `between`,
    /// `betweenDB` and `murk` from the lines between the beats up to order 6.
    func sumUp(_ look: inout EngineLook) {
        look.power = pointwiseMax(look.tones.power * 0.5 - look.noise, .zero) * look.inBand
        look.levelDB = level(look.power, look.inBand)
        sumUpBetween(&look)
        assert(look.power.min() >= 0)
    }

    /// Mean of the firing lines, dB.
    private func level(_ power: HalfOrders, _ inBand: HalfOrders) -> Double {
        var sum: Float = 0, n: Float = 0
        for i in 0..<CrankComb.slots where isFiring[i] && inBand[i] > 0 { sum += power[i]; n += 1 }
        assert(sum >= 0)
        return n > 0 && sum > 0 ? 10 * log10(Double(sum / n)) : -.infinity
    }

    /// A line that drowns in the noise says nothing: what is left of it after the noise is taken out jumps between nothing and far more than
    /// one cylinder. Such lines do not count, and below `fewest` others nothing is known.
    private func sumUpBetween(_ look: inout EngineLook) {
        var sorted = SIMD16<Float>(repeating: .infinity), n = 0, clear = 0, own = 0.0, relative = 0.0, atHalves = 0.0, halves = 0
        for i in 0..<HalfOrderMap.summed where isBetween[i] && look.inBand[i] > 0 {
            let u = cylinder(look.power, look.inBand, at: i)
            guard u > 0 else { continue }
            let noise = look.noise[i] / u
            var at = n
            while at > 0 && sorted[at - 1] > noise { sorted[at] = sorted[at - 1]; at -= 1 }
            sorted[at] = noise
            n += 1
            guard noise < EngineLook.drowned else { continue }
            let size = 10 * log10(Double(look.power[i] / u + 0.0009))           // 0.03 cylinders is nothing
            relative += size
            if HalfOrderMap.isHalf(i) { atHalves += size; halves += 1 }
            own += 10 * log10(Double(look.power[i] + 0.1 * look.noise[i]) + 1e-12)
            clear += 1
        }
        assert(clear <= n && n <= HalfOrderMap.summed)
        look.murk = n > 0 ? Double(sorted[n / 2]) : .infinity
        guard clear >= EngineLook.fewest else { return }
        look.between = relative / Double(clear)
        look.betweenDB = own / Double(clear)
        look.betweenHalves = halves > 0 ? atHalves / Double(halves) : look.between
        look.betweenWholes = clear > halves ? (relative - atHalves) / Double(clear - halves) : look.between
    }
    private static let summed = 12

    /// An engine at idle turns at less than half the redline, where nobody looks for it, and it is read at double its RPM. Then every second
    /// beat lies halfway between two that were taken for the beat, and at the other lines there is hardly anything. Of a hundred looks at a
    /// healthy or a misfiring engine whose RPM is right, two are like that too. A radial has no line halfway.
    func isReadDouble(_ look: EngineLook) -> Bool {
        var beat: Float = 0, halfway: Float = 0, others: Float = 0
        for i in 0..<HalfOrderMap.idleLines {
            if isFiring[i] { beat += look.power[i] } else if isBetween[i] {
                if 2 * ((i + 1) % beats) == beats { halfway += look.power[i] } else { others += look.power[i] }
            }
        }
        assert(beat >= 0 && halfway >= 0 && others >= 0)
        return halfway > HalfOrderMap.idleHalfway * beat && halfway > HalfOrderMap.idleOthers * others
    }
    private static let idleLines = 20
    private static let idleHalfway: Float = 0.2
    private static let idleOthers: Float = 3.0

    /// One cylinder's part of the beat around a line between two of them, squared: the mean of the firing lines beside it,
    /// divided among the cylinders. 0 when none is in the band. A cylinder that stops adds about this much to every line between.
    func cylinder(_ power: HalfOrders, _ inBand: HalfOrders, at i: Int) -> Float {
        assert(i >= 0 && i < CrankComb.slots)
        var sum: Float = 0, n: Float = 0
        if below[i] >= 0 && inBand[below[i]] > 0 { sum += power[below[i]]; n += 1 }
        if above[i] >= 0 && inBand[above[i]] > 0 { sum += power[above[i]]; n += 1 }
        assert(sum >= 0)
        return n > 0 ? sum / n / Float(beats * beats) : 0
    }
}

/// What 8 seconds of sound said about the engine.
struct EngineLook {
    static let seconds = 8.0
    /// RPM within the look may spread this far (share of RPM) for it to count at all, and for its tones to be compared.
    static let maxSpread = 0.012
    static let steadySpread = 0.006
    /// In voices and wind some RPM is found as well. It mostly spreads further than this, but in about one of seven looks at a voice it does not.
    static let mostSpread = 0.02
    static let minLock = 0.5
    /// RPM jumps, measured along the windows' RPM, count only up to so many times what is measured along a smooth curve.
    static let smoothTimes = 2.0
    /// With more noise than this between the beats (`murk`), what is heard there may be only noise.
    static let mostMurk = 0.5
    /// A line between the beats counts only with less noise in it than this, in cylinders squared, and it takes so many lines to say anything.
    static let drowned: Float = 0.5
    static let fewest = 4

    /// Seconds, on a clock that never jumps.
    var time = 0.0
    var rpm = Double.nan
    var spread = Double.infinity
    var tones = CrankTones()
    var inBand = HalfOrders.zero
    /// Mean square of the noise in each tone.
    var noise = HalfOrders.zero
    /// Mean square of each tone, without that noise.
    var power = HalfOrders.zero
    /// Mean of the firing lines, dB. It says how loud the engine is, so only differences mean anything.
    var levelDB = -Double.infinity
    /// How loud the lines between the beats are, dB: against one cylinder's part of the beat (0 = one cylinder's worth), and by themselves.
    var between = Double.nan
    var betweenDB = Double.nan
    /// The first of the two for the lines at half orders alone, and for those at whole ones.
    var betweenHalves = Double.nan, betweenWholes = Double.nan
    /// Noise in those lines, as a share of one cylinder's part (squared). Near 1 the sound says nothing about one cylinder. That is also
    /// how a wrong RPM looks, because the beat is not where it should be.
    var murk = Double.infinity
    /// How much RPM jumps from each quarter second to the next, in thousandths of RPM, and what the noise alone could make of it. Not a
    /// number when only one tone of the engine could be followed.
    var unevenness = Double.nan
    var unevennessNoise = 0.0
    /// Only when RPM was not steady: its largest change within 2.5 seconds as a share of RPM, and the highest and lowest RPM. What a single
    /// window says does not count, unless it is the first or the last.
    var swing = 0.0
    var top = Double.nan, low = Double.nan
    /// Climbing 1, level 0, descending -1.
    var way = 0
    /// Goes up when the device is moved: the tones of two places are not compared with each other.
    var place = 0
    /// While the watch doubts it: what was odd (`EngineWatch.Doubts`), and for how many seconds it has listened since then to what could clear it.
    var doubts = 0, waited = 0.0

    /// From two measurements, shares of RPM. Not a number when one of them is not: `min` would drop that.
    static func unevenness(_ jumps: Double, smooth: Double) -> Double {
        jumps.isFinite && smooth.isFinite ? 1_000 * min(jumps, smoothTimes * smooth) : .nan
    }

    var isHeard: Bool { rpm.isFinite }
    var isSteady: Bool { spread < EngineLook.steadySpread }
    /// It is an engine, and no voice or wind.
    var isFollowed: Bool { isHeard && spread < EngineLook.mostSpread }
}

/// Makes a look from 8 seconds of 4 kHz sound: RPM of its windows, then every tone in step with the crank.
///
/// CODING STANDARD: Power of Ten, as `CrankComb`. One instance per aircraft spec and analysis queue. A look takes about 10 ms of an M1's time.
final class EngineLookMaker {
    static let windows = (CrankComb.length - PowerplantDSP.windowLength) / PowerplantDSP.hopLength + 1
    /// In flight the engine turns at least at half the redline, and with a fixed-pitch prop it can be a little over it.
    static let rpmShare = 0.5...1.04
    /// Each window is searched this far from the RPM of the look. When that swings also further away, where it has to fit better by `farLead`
    /// (log10 units).
    static let nearShare = 0.06
    static let farShare = 0.14
    static let farLead = 0.2
    /// A swing is measured only where the tones stand out by this much, on average over the windows (log10 units). In the noise of a loud cabin
    /// some RPM always fits by 0.2 to 0.4, another one in each window.
    static let clear = 0.5
    /// RPM of the look does not hold for a window whose confidence is below this share of their mean: the throttle was moved within the look.
    static let oddWindow = 0.5

    let map: HalfOrderMap
    private let analyzer: EngineAnalyzer
    private let comb: CrankComb
    private var finder: RPMFinder
    private let band: ClosedRange<Double>
    private var track = [Double](repeating: 0, count: CrankComb.trackLength)
    private var middles = [Double](repeating: 0, count: CrankComb.trackLength)
    private var wide = [Double](repeating: 0, count: CrankComb.trackLength)

    init?(spec: PowerplantSpec) {
        guard let a = EngineAnalyzer(spec: spec) else { return nil }
        analyzer = a
        finder = RPMFinder(capacity: a.rates)
        comb = CrankComb(orders: a.orders)
        map = HalfOrderMap(orders: a.orders)
        band = EngineLookMaker.rpmShare.lowerBound * a.orders.rpmMax...EngineLookMaker.rpmShare.upperBound * a.orders.rpmMax
        assert(EngineLookMaker.windows == 13)
        assert(EngineLookMaker.windows + 5 == CrankComb.trackLength)
    }

    /// Not heard (`isHeard`) when there is no engine in the sound, or none that can be followed.
    func look(_ x: UnsafeBufferPointer<Float>, time: Double) -> EngineLook {
        var out = EngineLook()
        out.time = time
        guard x.count == CrankComb.length else { return out }
        let rpm = findRPM(x)
        guard rpm.isFinite else { return out }
        let spread = followRPM(x, near: rpm)
        if spread >= EngineLook.steadySpread { measureSwing(x, near: rpm, &out) }
        guard spread.isFinite else { return out }
        // Where the tones are weak, the windows' RPM jumps with the noise, and the crank seems to jump with it. Along a smooth curve it does not.
        // A loud propeller can move the phase as well, and does so only when it is measured the first way (`CrankComb.bell`).
        guard comb.measure(x, track: track, isBell: false) else { return out }
        let jumps = comb.unevenness / comb.rpm
        smoothTrack()
        guard comb.measure(x, track: track, isBell: true), comb.lock > EngineLook.minLock else { return out }
        out.rpm = comb.rpm
        out.spread = spread
        out.tones = comb.tones
        out.inBand = comb.inBand
        out.noise = noise()
        map.sumUp(&out)
        out.unevenness = EngineLook.unevenness(jumps, smooth: comb.unevenness / comb.rpm)
        out.unevennessNoise = comb.unevennessNoise / comb.rpm * 1_000
        assert(out.isHeard && out.unevennessNoise.isFinite)
        return out
    }

    private func window(_ x: UnsafeBufferPointer<Float>, _ i: Int) -> UnsafeBufferPointer<Float> {
        assert(i >= 0 && i < EngineLookMaker.windows)
        let from = i * PowerplantDSP.hopLength
        return UnsafeBufferPointer(rebasing: x[from..<from + PowerplantDSP.windowLength])
    }

    private func findRPM(_ x: UnsafeBufferPointer<Float>) -> Double {
        finder.begin()
        for i in 0..<RPMFinder.windows {
            guard analyzer.load(window(x, i * 4)), analyzer.rate(in: band, for: &finder) else { return .nan }
        }
        let rpm = finder.decide()
        assert(!rpm.isFinite || rpm > 0)
        return rpm
    }

    /// Every window near that RPM, and how far they spread. Infinite when one of them does not have it.
    private func followRPM(_ x: UnsafeBufferPointer<Float>, near rpm: Double) -> Double {
        assert(rpm > 0)
        var least = Double.infinity, sum = 0.0
        for i in 0..<EngineLookMaker.windows {
            guard analyzer.load(window(x, i)) else { return .infinity }
            let r = analyzer.find(near: rpm, within: EngineLookMaker.nearShare)
            guard r.rpm.isFinite else { return .infinity }
            track[i + 2] = r.rpm        // a window's middle is 1 s after its start
            least = min(least, r.confidence)
            sum += r.confidence
        }
        track[0] = track[2]
        track[1] = track[2]
        let last = EngineLookMaker.windows + 1
        for i in last + 1..<CrankComb.trackLength { track[i] = track[last] }
        assert(track.allSatisfy { $0 > 0 })
        let isOdd = least < EngineLookMaker.oddWindow * sum / Double(EngineLookMaker.windows)
        return isOdd ? max(spread(), EngineLook.maxSpread) : spread()
    }

    /// How far RPM swings. A stopped cylinder of four costs more than a tenth of it, so each window is also searched further away, and counts
    /// there when it fits much better than near by.
    private func measureSwing(_ x: UnsafeBufferPointer<Float>, near rpm: Double, _ out: inout EngineLook) {
        var sum = 0.0
        for i in 0..<EngineLookMaker.windows {
            guard analyzer.load(window(x, i)) else { return }
            let near = analyzer.find(near: rpm, within: EngineLookMaker.nearShare), far = analyzer.find(near: rpm, within: EngineLookMaker.farShare)
            let r = near.rpm.isFinite && far.confidence < near.confidence + EngineLookMaker.farLead ? near : far
            guard r.rpm.isFinite else { return }
            wide[i + 2] = r.rpm
            sum += r.confidence
        }
        guard sum > EngineLookMaker.clear * Double(EngineLookMaker.windows) else { return }
        let last = EngineLookMaker.windows + 1
        for i in 0..<2 { wide[i] = wide[2] }
        for i in last + 1..<CrankComb.trackLength { wide[i] = wide[last] }
        takeMiddles(wide)
        var swing = 0.0, top = 0.0, low = Double.infinity
        for i in 2...last {
            top = max(top, middles[i])
            low = min(low, middles[i])
            if i >= 7 { swing = max(swing, abs(middles[i] - middles[i - 5])) }
        }
        assert(top >= low && low > 0)
        out.swing = swing / rpm
        out.top = top
        out.low = low
    }

    /// Each window's RPM becomes the middle one of five, in `middles`.
    private func takeMiddles(_ v: [Double]) {
        let n = CrankComb.trackLength
        assert(v.count == n && middles.count == n)
        for i in 0..<n {
            var sorted = SIMD8<Double>(repeating: .infinity), count = 0
            for k in max(i - 2, 0)...min(i + 2, n - 1) {
                var at = count
                while at > 0 && sorted[at - 1] > v[k] { sorted[at] = sorted[at - 1]; at -= 1 }
                sorted[at] = v[k]
                count += 1
            }
            middles[i] = sorted[count / 2]
        }
    }

    /// Each window's RPM becomes the middle one of five, then a mean of five.
    private func smoothTrack() {
        let n = CrankComb.trackLength
        takeMiddles(track)
        for i in 0..<n {
            var sum = 0.0, weights = 0.0
            for k in max(i - 2, 0)...min(i + 2, n - 1) {
                let weight = Double(3 - abs(k - i))
                sum += weight * middles[k]
                weights += weight
            }
            track[i] = sum / weights
        }
        assert(track.allSatisfy { $0 > 0 })
        assert(middles.allSatisfy { $0 > 0 })
    }

    /// Standard deviation of the windows' RPM, as a share of it.
    private func spread() -> Double {
        let n = Double(EngineLookMaker.windows)
        var sum = 0.0, squares = 0.0
        for i in 0..<EngineLookMaker.windows { sum += track[i + 2] }
        let mean = sum / n
        for i in 0..<EngineLookMaker.windows { squares += (track[i + 2] - mean) * (track[i + 2] - mean) }
        assert(mean > 0)
        return (squares / n).squareRoot() / mean
    }

    /// The noise in each tone, from the quarter orders around it: the middle one of six, so that a strange tone in one of them does not count.
    private func noise() -> HalfOrders {
        var out = HalfOrders.zero
        for i in 0..<CrankComb.slots where comb.inBand[i] > 0 {
            var near = SIMD8<Float>(repeating: .infinity), n = 0
            for g in max(i - 2, 0)...min(i + 3, CrankComb.slots - 1) where comb.gaps[g].isFinite {
                var at = n
                while at > 0 && near[at - 1] > comb.gaps[g] { near[at] = near[at - 1]; at -= 1 }
                near[at] = comb.gaps[g]
                n += 1
            }
            guard n > 0 else { continue }
            let middle = (near[(n - 1) / 2] + near[n / 2]) / 2
            out[i] = middle / 0.69          // the middle of an exponential distribution is 0.69 of its mean
        }
        assert(out.min() >= 0)
        return out
    }
}
