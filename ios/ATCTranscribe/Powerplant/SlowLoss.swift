import Foundation

/// RPM that slides down in level flight, with a propeller of fixed pitch: ice in the carburetor, or a throttle that creeps.
///
/// Pilots move the throttle all the time, and RPM follows the airspeed. So it counts only when RPM lies under its usual value
/// of this stretch of level flight, is still falling, did not get there in a few steps (a hand on the throttle), and the airplane
/// is not slower by as much. Ground speed stands in for airspeed: a lower one excuses a fall, a higher one, which may be the
/// wind, never makes it worse.
///
/// It is slow and it misses some. RPM that has dropped by a tenth can still be a pilot who eased the throttle back little by little.
///
/// CODING STANDARD: Power of Ten. Fixed arrays; loops over at most 32 readings.
struct SlowLoss {
    struct Reading: Equatable {
        var time = 0.0, rpm = 0.0, groundKt = 0.0
    }

    static let capacity = 32
    /// Seconds from one reading to the next at least, and at most: after a longer hole the stretch begins anew.
    static let every = 24.0
    static let longestHole = 130.0
    /// The stretch, seconds: how far back it goes, and how old a reading must be to say what is usual.
    static let back = 720.0
    static let usualAge = 100.0
    static let shortest = 150.0
    /// Level: less climb or descent than this, feet a minute.
    static let levelFpm = 200.0
    /// RPM falls by a third of the share of the speed that is lost.
    static let speedShare = 0.35
    static let mostExcused = 0.2
    /// Shares of RPM: under the usual (with the speed taken into account, and as it was measured), and since about 2 minutes ago.
    static let limit = 0.04
    static let rawLimit = 0.065
    static let stillFalling = 0.006
    /// One step may make up this much of it, and the three largest falls from one reading to the next together that much. Without the second
    /// rule one simulated flight in six with a pilot who kept slowing down in steps was told that RPM slips, with it one in sixty. It costs a
    /// tenth of the ice.
    static let step = 0.45
    static let threeSteps = 0.55
    /// So close to the usual RPM the slide has not begun.
    static let atUsual = 0.997
    static let timesNeeded = 2
    /// RPM of a look may spread this far (share of RPM) and still count here.
    static let maxSpread = 0.02

    private var readings = [Reading](repeating: Reading(), count: SlowLoss.capacity)
    private(set) var count = 0
    private var times = 0
    /// It may be beginning: worth listening without a pause.
    private(set) var isNear = false
    /// RPM now, the one that was usual before, both as they were measured, and when that was last seen.
    private(set) var rpm = Double.nan
    private(set) var usualRPM = Double.nan
    private(set) var since = Double.nan

    private var speeds = [Double](repeating: 0, count: SlowLoss.capacity)
    private var fair = [Double](repeating: 0, count: SlowLoss.capacity)
    private var sorted = [Double](repeating: 0, count: SlowLoss.capacity)

    mutating func startOver() {
        count = 0
        times = 0
        isNear = false
        assert(count == 0)
    }

    /// One reading; true when RPM has slid down. `climbFpm` is nil when nobody knows.
    mutating func take(_ r: Reading, climbFpm: Double?) -> Bool {
        guard r.rpm.isFinite, r.rpm > 0 else { return false }
        guard let climbFpm, abs(climbFpm) < SlowLoss.levelFpm else { startOver(); return false }
        if count > 0 && r.time - readings[count - 1].time > SlowLoss.longestHole { startOver() }
        if count > 0 && r.time - readings[count - 1].time < SlowLoss.every - 0.5 { return false }
        var old = 0
        for i in 0..<count where r.time - readings[i].time >= SlowLoss.back { old = i + 1 }
        if count - old == SlowLoss.capacity { old += 1 }
        for i in old..<count { readings[i - old] = readings[i] }
        count -= old
        readings[count] = r
        count += 1
        assert(count <= SlowLoss.capacity)
        let isSliding = judge()
        times = isSliding ? times + 1 : 0
        guard times >= SlowLoss.timesNeeded else { return false }
        times = 0
        return true
    }

    private mutating func judge() -> Bool {
        isNear = false
        let now = readings[count - 1].time
        var past = 0
        for i in 0..<count where now - readings[i].time >= SlowLoss.usualAge { past = i + 1 }
        guard count >= 6, past >= 4, now - readings[0].time >= SlowLoss.shortest else { return false }
        takeSpeedOut()
        let last = middle(fair, count - 3..<count), usual = upperQuarter(fair, past), fall = 1 - last / usual
        for i in 0..<count { speeds[i] = readings[i].rpm }
        usualRPM = upperQuarter(speeds, past)
        rpm = readings[count - 1].rpm
        let raw = 1 - middle(speeds, count - 3..<count) / usualRPM, from = lastAtUsual(past, usual)
        since = readings[from].time
        isNear = fall > 0.7 * SlowLoss.limit
        guard fall > SlowLoss.limit, raw > SlowLoss.rawLimit else { return false }
        assert(usual > last)
        return isStillFalling(last, now) && largestStep(from) < SlowLoss.step * (usual - last)
            && threeLargest(from) < SlowLoss.threeSteps * (readings[from].rpm - readings[count - 1].rpm)
    }

    /// Each RPM as it would be at the speed of now, in `fair`.
    private mutating func takeSpeedOut() {
        assert(count >= 4 && count <= SlowLoss.capacity)
        for i in 0..<count {
            for k in 0..<3 { sorted[k] = readings[min(max(i + k - 1, 0), count - 1)].groundKt }
            // At the ends two readings are left, and the middle of two is their mean.
            speeds[i] = i == 0 || i == count - 1 ? (sorted[1] + sorted[i == 0 ? 2 : 0]) / 2 : SlowLoss.middle(sorted[0], sorted[1], sorted[2])
        }
        for k in 0..<4 { sorted[k] = readings[count - 4 + k].groundKt }
        let lowest = min(sorted[0], sorted[1], sorted[2], sorted[3]), highest = max(sorted[0], sorted[1], sorted[2], sorted[3])
        let kt = max((sorted[0] + sorted[1] + sorted[2] + sorted[3] - lowest - highest) / 2, 20)
        for i in 0..<count {
            let excused = min(max(SlowLoss.speedShare * (speeds[i] / kt - 1), 0), SlowLoss.mostExcused)
            fair[i] = readings[i].rpm * (1 - excused)
        }
        assert(fair[count - 1] > 0)
    }

    private func isStillFalling(_ last: Double, _ now: Double) -> Bool {
        assert(last > 0)
        var first = count, end = 0
        for i in 0..<count where now - readings[i].time >= 75 && now - readings[i].time <= 170 { first = min(first, i); end = i + 1 }
        guard first < end else { return false }
        return 1 - last / middle(fair, first..<end) > SlowLoss.stillFalling
    }

    /// The last of the first `past` readings that is at the usual RPM.
    private func lastAtUsual(_ past: Int, _ usual: Double) -> Int {
        assert(past > 0 && past <= count)
        var from = 0
        for i in 0..<past where fair[i] >= usual * SlowLoss.atUsual { from = i }
        return from
    }

    /// The largest drop from one reading to the middle of the next three, from that reading on.
    private func largestStep(_ from: Int) -> Double {
        assert(from >= 0 && from < count)
        var most = 0.0
        for a in from..<count - 1 { most = max(most, fair[a] - middle(fair, a + 1..<min(a + 4, count))) }
        assert(most >= 0)
        return most
    }

    /// The three largest falls of RPM from one reading to the next, together.
    private func threeLargest(_ from: Int) -> Double {
        assert(from >= 0 && from < count)
        var largest = SIMD4<Double>.zero
        for i in from..<count - 1 {
            let fall = readings[i].rpm - readings[i + 1].rpm
            var at = 3
            while at > 0 && largest[at - 1] < fall { largest[at] = largest[at - 1]; at -= 1 }
            if at < 3 { largest[at] = fall }
        }
        assert(largest[0] >= largest[1] && largest[1] >= largest[2])
        return largest[0] + largest[1] + largest[2]
    }

    // MARK: middle values

    private static func middle(_ a: Double, _ b: Double, _ c: Double) -> Double { max(min(a, b), min(max(a, b), c)) }

    private func middle(_ v: [Double], _ r: Range<Int>) -> Double { quantile(v, r, 0.5) }
    private func upperQuarter(_ v: [Double], _ n: Int) -> Double { quantile(v, 0..<n, 0.75) }

    /// Between the two nearest values, as numpy does it.
    private func quantile(_ v: [Double], _ r: Range<Int>, _ share: Double) -> Double {
        assert(!r.isEmpty && r.upperBound <= SlowLoss.capacity)
        var s = SIMD32<Double>(repeating: 0), n = 0
        for i in r {
            var at = n
            while at > 0 && s[at - 1] > v[i] { s[at] = s[at - 1]; at -= 1 }
            s[at] = v[i]
            n += 1
        }
        let at = share * Double(n - 1), k = Int(at), next = min(k + 1, n - 1)
        assert(n == r.count)
        return s[k] + (at - Double(k)) * (s[next] - s[k])
    }
}
