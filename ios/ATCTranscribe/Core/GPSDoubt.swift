import Foundation

/// Metres north and east from one place to another.
struct GPSOffset: Equatable, Sendable {
    var north: Double, east: Double

    init(north: Double, east: Double) { self.north = north; self.east = east }
    init(from a: Coord, to b: Coord) {
        north = (b.lat - a.lat) * 111_320
        east = (b.lon - a.lon) * 111_320 * cos(a.lat * .pi / 180)
    }

    var length: Double { (north * north + east * east).squareRoot() }
    var reversed: GPSOffset { GPSOffset(north: -north, east: -east) }

    /// `drift`: how far the aircraft may be from where it was expected, after a gap. Never more than half way, or
    /// staying put would count as going back.
    func isLike(_ o: GPSOffset, drift: Double = 0) -> Bool {
        let n = north - o.north, e = east - o.east
        let near = GPSPath.nearM + 0.25 * o.length + drift
        return (n * n + e * e).squareRoot() <= (drift > 0 ? min(near, 0.5 * o.length) : near)
    }
}

extension DeviceFix {
    /// Where it would be `dt` later, going straight on.
    func carriedOn(_ dt: Double) -> Coord {
        GPSPath(from: coord, before: GPSVelocity(mps: groundSpeedMps ?? 0, courseDeg: courseDeg ?? 0, at: timestamp), for: dt).straight
    }
    /// The aircraft could not have flown from this fix to that one.
    func isLeap(to b: DeviceFix, mps: Double? = nil) -> Bool {
        let fastest = max(mps ?? groundSpeedMps ?? 0, b.groundSpeedMps ?? 0)
        let reach = fastest * 1.15 * b.timestamp.timeIntervalSince(timestamp) + 150 + horizontalAccuracyM + b.horizontalAccuracyM
        return GPSPath.metres(coord, b.coord) > reach
    }
}

/// A position that stepped away and has not come back. It follows the false track, and knows the way back.
///
/// Time does not end this, and nor does a false position that says it has landed. What ends it is a leap OFF the
/// false track to a place the aircraft can be, that then holds: for 20 seconds if it is just where the true position
/// should be, for minutes if it is only possible. A false signal that comes and goes leaps back to a place already
/// known to be false, so that is told from coming back.
struct GPSDoubt: Equatable, Sendable {
    enum Place: Equatable, Sendable { case stillFalse, expected, likely, possible, elsewhere }

    struct Back: Equatable, Sendable { var neededS: Double; var steadyS = 0.0 }

    static let expectedS = 20.0
    static let likelyS = 180.0
    static let possibleS = 300.0
    /// Longer than this between good fixes is a gap.
    static let gapS = 5.0
    /// Across a longer gap the way back is only likely, not expected.
    static let knownGapS = 120.0
    static let restMps = 15.0
    static let flyingMps = 43.0

    let offset: GPSOffset
    /// The last fix before the step, and the fastest the aircraft went before it.
    let anchor: DeviceFix
    let anchorMps: Double
    /// The last good fix on the false track, and the last good fix of any kind.
    private(set) var falseTrack: DeviceFix
    private var latest: DeviceFix
    private(set) var back: Back?
    /// The false place stands still, and the aircraft did not stop there: it leapt there. Its speed and height say
    /// nothing about whether the flight is over.
    private(set) var isFalseRest: Bool

    init(offset: GPSOffset, anchor: DeviceFix, anchorMps: Double, at fix: DeviceFix) {
        self.offset = offset
        self.anchor = anchor
        self.anchorMps = anchorMps
        falseTrack = fix
        latest = fix
        isFalseRest = Self.isAtRest(fix)
    }

    static func isAtRest(_ f: DeviceFix) -> Bool { (f.groundSpeedMps ?? 0) < restMps }

    /// Take the next good fix. True when the position has come back.
    mutating func note(_ fix: DeviceFix) -> Bool {
        let dt = fix.timestamp.timeIntervalSince(latest.timestamp)
        guard dt > 0 else { return false }
        assert(fix.horizontalAccuracyM >= 0, "an invalid fix must not reach this")
        let leapt = latest.isLeap(to: fix)
        latest = fix
        if leapt || dt > Self.gapS { judge(fix, leapt: leapt) }
        guard var b = back else {
            falseTrack = fix
            if leapt { isFalseRest = Self.isAtRest(fix) }
            if (fix.groundSpeedMps ?? 0) >= Self.flyingMps { isFalseRest = false }
            return false
        }
        b.steadyS += min(dt, Self.gapS)
        back = b
        return b.steadyS >= b.neededS
    }

    private mutating func judge(_ fix: DeviceFix, leapt: Bool) {
        let p = place(of: fix)
        if p == .stillFalse || p == .elsewhere {
            if leapt || p == .stillFalse { back = nil }
            return
        }
        guard leapt || back == nil else { return }             // a short gap on the way back starts nothing again
        let leftRest = Self.isAtRest(falseTrack) && !Self.isAtRest(fix)
        if p == .expected {
            back = Back(neededS: Self.expectedS)
        } else if p == .likely || leftRest {
            back = Back(neededS: Self.likelyS)
        } else if leapt {
            back = Back(neededS: Self.possibleS)
        }
        assert(back == nil || back?.steadyS == 0, "the wait starts from nothing")
    }

    func place(of fix: DeviceFix) -> Place {
        let dt = max(fix.timestamp.timeIntervalSince(falseTrack.timestamp), 0)
        let step = GPSOffset(from: falseTrack.carriedOn(dt), to: fix.coord)
        let drift = dt > Self.gapS ? GPSPath.driftShare * (falseTrack.groundSpeedMps ?? 0) * dt : 0
        if Self.isAtRest(falseTrack) {
            if step.length <= 500 { return .stillFalse }
        } else if step.length <= min(GPSPath.nearM + 0.25 * offset.length + drift, 0.5 * offset.length) {
            return .stillFalse
        }
        if step.isLike(offset.reversed, drift: drift) { return dt <= Self.knownGapS ? .expected : .likely }
        if step.isLike(offset) { return .elsewhere }           // the same step again leads further away
        return anchor.isLeap(to: fix, mps: anchorMps) ? .elsewhere : .possible
    }
}

/// What a false position was like, kept for a while after it ended. The same one again is told in seconds.
struct GPSDoubtMemory: Equatable, Sendable {
    let offset: GPSOffset
    let falseTrack: DeviceFix
    let until: Date

    static let keptS = 1800.0
    static let maxGapS = 30.0

    init(_ d: GPSDoubt, now: Date) {
        offset = d.offset
        falseTrack = d.falseTrack
        until = now.addingTimeInterval(Self.keptS)
    }

    func isAgain(from last: DeviceFix, to fix: DeviceFix) -> Bool {
        let dt = fix.timestamp.timeIntervalSince(last.timestamp)
        guard dt > 0, fix.timestamp < until else { return false }
        let leapt = last.isLeap(to: fix)
        if GPSDoubt.isAtRest(falseTrack) {
            return leapt && GPSPath.metres(falseTrack.coord, fix.coord) <= 500
        }
        return (leapt || (dt > GPSDoubt.gapS && dt <= Self.maxGapS))
            && GPSOffset(from: last.carriedOn(dt), to: fix.coord).isLike(offset)
    }
}
