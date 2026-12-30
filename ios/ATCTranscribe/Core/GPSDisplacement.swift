import Foundation

/// Tells a position that has been MOVED from one that only looked odd for a moment.
///
/// One pair of fixes cannot tell them apart. A receiver coming out from under a wing, a stray Wi-Fi fix and a
/// single corrupt reading all put the aircraft miles away for a second, and calling each of those "spoofing"
/// is how the warning came on all the time. So this keeps the path the aircraft was flying, moved along by the
/// receiver's own speed and course, and waits. It says yes only when all of this holds:
///
/// * the fixes were good, with no gap, for a minute before the step;
/// * the step is far more than the aircraft could have flown;
/// * the fixes stay good for half a minute after it, and never come back to the path.
///
/// Bounded: a handful of values, no history and no loops.
struct GPSDisplacement: Equatable, Sendable {

    struct Config: Equatable, Sendable {
        /// A fix this good is a claim. Anything coarser is an estimate, and a step from or to one is a correction.
        var goodM = 30.0
        var steadyForS = 60.0
        /// Longer than this between two fixes is a gap, and a step across a gap means nothing.
        var maxGapS = 5.0
        var stepM = 500.0
        var confirmS = 30.0
        var confirmFixes = 10
        /// Back on the path: within this, plus a share of the distance flown since, because the path drifts.
        var returnM = 250.0
        var driftShare = 0.15
        /// How long the doubt is kept once confirmed. From then on the new track is all there is to compare with.
        var holdS = 300.0
    }

    let config: Config
    private var steadySince: Date?
    /// Where the aircraft would be had it not stepped; nil unless a step is being watched.
    private var path: Coord?
    private var steppedAt: Date?
    private var fixesSince = 0
    private var flownM = 0.0
    private var confirmedUntil: Date?
    private(set) var displacedM: Double?

    init(config: Config = .init()) { self.config = config }

    /// A step has been seen and is being watched.
    var isWatching: Bool { path != nil }

    func isConfirmed(at now: Date) -> Bool { confirmedUntil.map { now < $0 } ?? false }

    /// Take the next fix. `jumped`: it is further from the last one than the aircraft could have flown.
    mutating func note(prev: DeviceFix?, fix: DeviceFix, jumped: Bool) {
        let dt = prev.map { fix.timestamp.timeIntervalSince($0.timestamp) } ?? .infinity
        let good = fix.horizontalAccuracyM <= config.goodM
        let joined = good && dt > 0 && dt <= config.maxGapS
        if isWatching {
            if joined { watch(fix, dt: dt, jumped: jumped) } else { stopWatching() }
        } else if joined, jumped, let prev {
            startWatching(prev: prev, fix: fix, dt: dt)
        }
        steadySince = good ? (joined ? (steadySince ?? fix.timestamp) : fix.timestamp) : nil
        if let until = confirmedUntil, fix.timestamp >= until { confirmedUntil = nil; displacedM = nil }
    }

    private mutating func startWatching(prev: DeviceFix, fix: DeviceFix, dt: Double) {
        guard let since = steadySince, prev.timestamp.timeIntervalSince(since) >= config.steadyForS,
              let expected = Self.moved(prev.coord, by: prev, for: dt),
              Self.metres(expected, fix.coord) >= config.stepM else { return }
        path = expected
        steppedAt = fix.timestamp
        fixesSince = 1
        flownM = 0
    }

    private mutating func watch(_ fix: DeviceFix, dt: Double, jumped: Bool) {
        guard let from = path, let since = steppedAt, let here = Self.moved(from, by: fix, for: dt) else {
            stopWatching()                                   // no speed or course: the path cannot be kept
            return
        }
        path = here
        flownM += (fix.groundSpeedMps ?? 0) * dt
        let away = Self.metres(here, fix.coord)
        if away <= config.returnM + config.driftShare * flownM + fix.horizontalAccuracyM {
            stopWatching()                                   // it came back: a glitch
            return
        }
        if jumped { steppedAt = fix.timestamp; fixesSince = 0 }   // still leaping about, not a track
        fixesSince += 1
        guard fix.timestamp.timeIntervalSince(jumped ? fix.timestamp : since) >= config.confirmS,
              fixesSince >= config.confirmFixes else { return }
        displacedM = away
        confirmedUntil = fix.timestamp.addingTimeInterval(config.holdS)
        stopWatching()
    }

    private mutating func stopWatching() {
        path = nil
        steppedAt = nil
        fixesSince = 0
        flownM = 0
    }

    private static func metres(_ a: Coord, _ b: Coord) -> Double { Geo.nmBetween(a, b) * 1852 }

    /// `from`, moved at the speed and course this fix reports. nil when it reports none.
    private static func moved(_ from: Coord, by fix: DeviceFix, for dt: Double) -> Coord? {
        guard let mps = fix.groundSpeedMps, mps.isFinite, let course = fix.courseDeg, course.isFinite else { return nil }
        guard mps > 0 else { return from }
        return Geo.point(from: from, bearingDeg: course, distanceNm: mps * dt / 1852)
    }
}
