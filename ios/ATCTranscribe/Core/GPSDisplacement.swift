import Foundation

/// Where the aircraft would be had an odd reading not come: carried on by what the receiver now says, and
/// straight on at what it said before. A wild reading often brings a wild speed with it, and an aircraft turns,
/// so coming back to either one is coming back.
struct GPSPath: Equatable, Sendable {
    private(set) var reported: Coord
    private(set) var straight: Coord
    private let before: GPSVelocity
    private var reportedM = 0.0
    private var straightM = 0.0

    /// Within this, plus a share of the distance flown since, because the path drifts.
    static let nearM = 250.0
    static let driftShare = 0.15

    init(from c: Coord, before: GPSVelocity, for dt: Double) {
        self.before = before
        straight = Self.moved(c, before.mps, before.courseDeg, dt)
        reported = straight
    }

    mutating func advance(by fix: DeviceFix, for dt: Double) {
        straight = Self.moved(straight, before.mps, before.courseDeg, dt)
        straightM += before.mps * dt
        let mps = fix.groundSpeedMps ?? before.mps, course = fix.courseDeg ?? before.courseDeg
        reported = Self.moved(reported, mps, course, dt)
        reportedM += mps * dt
    }

    /// How far the fix is from the nearer of the two.
    func away(_ fix: DeviceFix) -> Double {
        min(Self.metres(reported, fix.coord), Self.metres(straight, fix.coord))
    }

    func isNear(_ fix: DeviceFix) -> Bool {
        let near = Self.nearM + fix.horizontalAccuracyM
        return Self.metres(reported, fix.coord) <= near + Self.driftShare * reportedM
            || Self.metres(straight, fix.coord) <= near + Self.driftShare * straightM
    }

    static func metres(_ a: Coord, _ b: Coord) -> Double { Geo.nmBetween(a, b) * 1852 }

    private static func moved(_ c: Coord, _ mps: Double, _ course: Double, _ dt: Double) -> Coord {
        guard mps.isFinite, course.isFinite, mps > 0, dt > 0 else { return c }
        return Geo.point(from: c, bearingDeg: course, distanceNm: mps * dt / 1852)
    }
}

/// Keeps the flight recorder off a point nothing has confirmed yet. Any signal can throw one, good or poor, so
/// this asks nothing about accuracy, unlike `GPSDisplacement`, which accuses and has to.
///
/// It ends when the position comes back, or has been steady in its new place for half a minute. It never lasts
/// more than a minute: a signal that leaps about for an hour is still a flight.
struct GPSJumpHold: Equatable, Sendable {
    private var path: GPSPath?
    private var startedAt = Date.distantPast
    private var jumpedAt = Date.distantPast
    private var restUntil = Date.distantPast

    static let steadyS = 30.0
    static let longestS = 60.0

    var isHolding: Bool { path != nil }

    mutating func note(prev: DeviceFix?, fix: DeviceFix, jumped: Bool, before: GPSVelocity?) {
        guard let prev else { return }
        let now = fix.timestamp, dt = now.timeIntervalSince(prev.timestamp)
        if var p = path {
            p.advance(by: fix, for: dt)
            path = p
            if jumped { jumpedAt = now }
            if p.isNear(fix) || now.timeIntervalSince(jumpedAt) >= Self.steadyS {
                path = nil
            } else if now.timeIntervalSince(startedAt) >= Self.longestS {
                path = nil
                restUntil = now.addingTimeInterval(Self.longestS)
            }
        } else if jumped, now >= restUntil {
            path = GPSPath(from: prev.coord, before: before ?? GPSVelocity(mps: 0, courseDeg: 0, at: now), for: dt)
            startedAt = now
            jumpedAt = now
        }
    }
}

/// Tells a position that has been MOVED from one that only looked odd for a moment.
///
/// One pair of fixes cannot tell them apart. A receiver coming out from under a wing, a stray Wi-Fi fix and a
/// single corrupt reading all put the aircraft miles away for a second, and calling each of those "spoofing"
/// is how the warning came on all the time. So this keeps the path the aircraft was flying and waits. It says
/// yes only when all of this holds:
///
/// * the fixes were good and moving as they said they were, with no gap, for a minute before the step;
/// * the aircraft could not have flown to the new place from any of its places in the last 22 seconds. A
///   receiver that freezes, or runs straight on through a turn, catches up with a step, and that is the TRUE place;
/// * the fixes stay good for half a minute after it, and never come back.
///
/// The price is that a small step goes unnoticed: under about half a mile at 116 kt, more when faster.
///
/// Bounded: `trail` holds at most `maxTrail` fixes and is the only loop.
struct GPSDisplacement: Equatable, Sendable {

    struct Config: Equatable, Sendable {
        /// A fix this good is a claim. Anything coarser is an estimate, and a step from or to one is a correction.
        var goodM = 30.0
        var steadyForS = 60.0
        /// Longer than this without a good fix is a gap, and a step across a gap means nothing.
        var maxGapS = 5.0
        var stepM = 500.0
        var confirmS = 30.0
        var confirmFixes = 10
        /// Still leaping about after this long, it is noise.
        var watchS = 60.0
        /// How far back a place may be that the aircraft could have flown from. Longer than a receiver runs on
        /// through a turn, and no longer: half a minute already excused a step of two miles straight back.
        var lookBackS = 22.0
        /// Wind on the tail after a turn, and the rounding of a corner.
        var reachFactor = 1.15
        var reachSlackM = 150.0
        /// Claiming a speed and staying put for this long, the receiver has frozen.
        var frozenS = 5.0
        /// How long the position is called doubtful once confirmed. After that it is only `isUnresolved`.
        var holdS = 300.0
        /// A false position that was here before is told again after this long.
        var againS = 10.0
        var againFixes = 5
    }

    static let maxTrail = 32

    let config: Config
    private var steadySince: Date?
    /// Good fixes of the last `lookBackS`, about one a second. Not added to while a step is being watched.
    private var trail: [DeviceFix] = []
    /// The last place that was a real move from the one before it.
    private var movedTo: Coord?
    private var movedAt = Date.distantPast
    private var path: GPSPath?
    private var startedAt = Date.distantPast
    private var steppedAt = Date.distantPast
    private var watchedAt = Date.distantPast
    private var fixesSince = 0
    private var confirmedUntil: Date?
    /// The last fix before the step being watched, and whether the step is one seen before.
    private var steppedFrom: DeviceFix?
    private var isAgain = false
    private var lastGood: DeviceFix?
    private var doubt: GPSDoubt?
    private var memory: GPSDoubtMemory?
    private(set) var displacedM: Double?

    init(config: Config = .init()) { self.config = config }

    /// A step has been seen and is being watched.
    var isWatching: Bool { path != nil }

    /// Not while it seems to be coming back: then it is only unresolved.
    func isConfirmed(at now: Date) -> Bool { doubt?.back == nil && (confirmedUntil.map { now < $0 } ?? false) }

    /// The position stepped away and has not been seen to come back. Time alone does not make it right, so this
    /// lasts until it does come back, or the flight is over, or the pilot says it is right.
    var isUnresolved: Bool { doubt != nil }
    /// See `GPSDoubt.isFalseRest`.
    var isFalseRest: Bool { doubt?.isFalseRest ?? false }

    /// Take the next fix. `jumped`: it is further from the last one than the aircraft could have flown. `odd`:
    /// that, or a speed that cannot be right. `before`: what the aircraft was doing until now.
    mutating func note(prev: DeviceFix?, fix: DeviceFix, jumped: Bool, odd: Bool, before: GPSVelocity?) {
        let now = fix.timestamp
        let dt = prev.map { now.timeIntervalSince($0.timestamp) } ?? .infinity
        let good = fix.horizontalAccuracyM <= config.goodM
        if let until = confirmedUntil, now >= until { confirmedUntil = nil }
        defer { if good { lastGood = fix } }
        if doubt != nil {
            if good { noteDoubt(fix) }
            return
        }
        let joined = good && dt > 0 && dt <= config.maxGapS
        let wasWatching = isWatching
        if wasWatching {
            watch(fix, good: good, jumped: jumped)
        } else if good, let last = lastGood, memory?.isAgain(from: last, to: fix) == true {
            startWatch(from: last, fix: fix, before: before, again: true)
        } else if joined, jumped, let prev {
            noteStep(prev: prev, fix: fix, dt: dt, before: before)
        }
        // An odd reading that is not being watched starts the minute again. A wild one would otherwise be taken
        // for the path, and the true track, coming back, for the step.
        let upset = isFrozen(fix) || (odd && !wasWatching && !isWatching)
        steadySince = !good ? nil : (joined && !upset ? (steadySince ?? now) : now)
        if good, !isWatching, doubt == nil { addToTrail(fix) }
    }

    private mutating func noteDoubt(_ fix: DeviceFix) {
        guard var d = doubt else { return }
        let isBack = d.note(fix)
        doubt = isBack ? nil : d
        guard isBack else { return }
        memory = GPSDoubtMemory(d, now: fix.timestamp)
        confirmedUntil = nil
        displacedM = nil
        steadySince = fix.timestamp.addingTimeInterval(-(d.back?.steadyS ?? 0))
        addToTrail(fix)
        assert(!isUnresolved && !isWatching, "it has come back")
    }

    /// The feed was stopped for a moment. A confirmed displacement is still one; everything else starts again.
    mutating func interrupt() {
        path = nil
        steadySince = nil
        movedTo = nil
        trail.removeAll()
    }

    private mutating func noteStep(prev: DeviceFix, fix: DeviceFix, dt: Double, before: GPSVelocity?) {
        guard let before, fix.timestamp.timeIntervalSince(before.at) <= config.steadyForS else { return }
        let start = GPSPath(from: prev.coord, before: before, for: dt)
        let step = GPSOffset(from: start.straight, to: fix.coord)
        guard let since = steadySince, prev.timestamp.timeIntervalSince(since) >= config.steadyForS,
              step.length >= config.stepM, !couldHaveFlown(to: fix) else { return }
        startWatch(from: prev, fix: fix, before: before, again: false)
    }

    private mutating func startWatch(from last: DeviceFix, fix: DeviceFix, before: GPSVelocity?, again: Bool) {
        let dt = fix.timestamp.timeIntervalSince(last.timestamp)
        assert(dt > 0 && !isUnresolved, "a watch starts with a step")
        path = GPSPath(from: last.coord, before: before ?? GPSVelocity(mps: 0, courseDeg: 0, at: last.timestamp), for: dt)
        steppedFrom = last
        isAgain = again
        startedAt = fix.timestamp
        steppedAt = fix.timestamp
        watchedAt = fix.timestamp
        fixesSince = 1
    }

    private mutating func watch(_ fix: DeviceFix, good: Bool, jumped: Bool) {
        let now = fix.timestamp, dt = now.timeIntervalSince(watchedAt)
        guard var p = path, dt <= config.maxGapS else { path = nil; return }
        guard good else { return }                             // one coarse fix is not an answer; a few seconds are
        p.advance(by: fix, for: dt)
        path = p
        watchedAt = now
        if p.isNear(fix) || (jumped && couldHaveFlown(to: fix)) || now.timeIntervalSince(startedAt) > config.watchS {
            path = nil                                         // it came back, or it will not settle
            return
        }
        if jumped { steppedAt = now; fixesSince = 0 }          // still leaping about, not a track
        fixesSince += 1
        guard now.timeIntervalSince(steppedAt) >= (isAgain ? config.againS : config.confirmS),
              fixesSince >= (isAgain ? config.againFixes : config.confirmFixes), let from = steppedFrom else { return }
        displacedM = p.away(fix)
        let fastest = trail.reduce(from.groundSpeedMps ?? 0) { max($0, $1.groundSpeedMps ?? 0) }
        doubt = GPSDoubt(offset: GPSOffset(from: p.reported, to: fix.coord), anchor: from, anchorMps: fastest, at: fix)
        confirmedUntil = now.addingTimeInterval(config.holdS)
        path = nil
        trail.removeAll()                                      // the old track is no place to have flown from
    }

    private func couldHaveFlown(to fix: DeviceFix) -> Bool {
        assert(trail.count <= Self.maxTrail, "the trail is bounded")
        let mps = trail.reduce(fix.groundSpeedMps ?? 0) { max($0, $1.groundSpeedMps ?? 0) }
        return trail.contains {
            let reach = mps * config.reachFactor * fix.timestamp.timeIntervalSince($0.timestamp)
            return GPSPath.metres($0.coord, fix.coord)
                <= reach + config.reachSlackM + $0.horizontalAccuracyM + fix.horizontalAccuracyM
        }
    }

    private mutating func addToTrail(_ fix: DeviceFix) {
        if let last = trail.last, fix.timestamp.timeIntervalSince(last.timestamp) < 0.9 { return }
        trail.append(fix)
        let oldest = config.lookBackS
        trail.removeAll { fix.timestamp.timeIntervalSince($0.timestamp) > oldest }
        if trail.count > Self.maxTrail { trail.removeFirst(trail.count - Self.maxTrail) }
    }

    private mutating func isFrozen(_ fix: DeviceFix) -> Bool {
        guard let mps = fix.groundSpeedMps, mps >= 10, let from = movedTo else {
            movedTo = fix.coord
            movedAt = fix.timestamp
            return false
        }
        let elapsed = fix.timestamp.timeIntervalSince(movedAt)
        if GPSPath.metres(from, fix.coord) >= 0.2 * mps * elapsed {
            movedTo = fix.coord
            movedAt = fix.timestamp
            return false
        }
        return elapsed >= config.frozenS
    }
}
