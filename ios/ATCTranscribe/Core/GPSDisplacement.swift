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

    func straightDistance(to fix: DeviceFix) -> Double { Self.metres(straight, fix.coord) }

    func nearest(to fix: DeviceFix) -> Coord {
        Self.metres(reported, fix.coord) <= Self.metres(straight, fix.coord) ? reported : straight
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
        /// How long the places where a false position stood are remembered once it is believed again.
        var rememberS = 3600.0
        /// A last sure place older than this says nothing about where the aircraft can be now.
        var sureForS = 120.0
        /// How long the present track may itself be the false one, after it began somewhere unexplained.
        var unsureForS = 1800.0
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
    /// The last fix with a steady minute behind it.
    private var sure: DeviceFix?
    private var unsureUntil = Date.distantPast
    /// The last fix before the step being watched.
    private var steppedFrom: DeviceFix?
    /// Where it came to, when the step began with a lost signal.
    private var arrived: DeviceFix?
    private var doubt: GPSDoubt?
    private var falsePlaces: [Coord] = []
    private var rememberedUntil = Date.distantPast
    private(set) var displacedM: Double?

    init(config: Config = .init()) { self.config = config }

    /// A step has been seen and is being watched.
    var isWatching: Bool { path != nil }

    /// Not while it seems to be coming back: then it is only unresolved.
    func isConfirmed(at now: Date) -> Bool { (doubt?.heldS == nil || doubt?.isUnsure == true) && (confirmedUntil.map { now < $0 } ?? false) }

    /// The position stepped away and is not yet believed again. See `GPSDoubt` for what ends it.
    var isUnresolved: Bool { doubt != nil }

    /// Take the next fix. `jumped`: it is further from the last one than the aircraft could have flown. `odd`:
    /// that, or a speed that cannot be right. `before`: what the aircraft was doing until now.
    mutating func note(prev: DeviceFix?, fix: DeviceFix, jumped: Bool, odd: Bool, before: GPSVelocity?) {
        let now = fix.timestamp
        let dt = prev.map { now.timeIntervalSince($0.timestamp) } ?? .infinity
        let good = fix.horizontalAccuracyM <= config.goodM
        if let until = confirmedUntil, now >= until { confirmedUntil = nil }
        if doubt != nil {
            if good { noteDoubt(fix) }
            return
        }
        if good, let last = trail.last, now < rememberedUntil, GPSDoubt.isKnown(fix, among: falsePlaces), !couldHaveFlown(to: fix),
           now.timeIntervalSince(last.timestamp) <= config.sureForS || GPSDoubt.isOutOfReach(fix, from: last) {
            accuse(fix, from: last.coord, anchor: last)       // it was false here before
            return
        }
        let joined = good && dt > 0 && dt <= config.maxGapS
        let wasWatching = isWatching
        if wasWatching {
            watch(fix, good: good, jumped: jumped)
        } else if joined, jumped, let prev {
            noteStep(prev: prev, fix: fix, dt: dt, before: before)
        }
        if !isWatching, good, !joined || (!wasWatching && (jumped || isAfterCoarse(prev))) {
            noteUnsureStep(fix)
            if !isWatching { noteUnexplained(fix) }
        }
        // An odd reading that is not being watched starts the minute again. A wild one would otherwise be taken
        // for the path, and the true track, coming back, for the step.
        let upset = isFrozen(fix) || (odd && !wasWatching && !isWatching)
        steadySince = !good ? nil : (joined && !upset ? (steadySince ?? now) : now)
        if good, !isWatching {
            addToTrail(fix)
            if let since = steadySince, now.timeIntervalSince(since) >= config.steadyForS { sure = fix }
        }
    }

    private mutating func noteDoubt(_ fix: DeviceFix) {
        guard var d = doubt else { return }
        assert(path == nil, "a doubted position is not watched as well")
        let leapt = !trail.isEmpty && !couldHaveFlown(to: fix, unknownMps: GPSDoubt.leastTopMps)
        if leapt { trail.removeAll() }
        addToTrail(fix)
        let wasOnFalseTrack = d.heldS == nil
        let isBack = d.note(fix, leapt: leapt)
        if wasOnFalseTrack, d.heldS != nil {                   // the false track is no place to have flown from
            trail.removeAll()
            addToTrail(fix)
        }
        doubt = isBack ? nil : d
        guard isBack else { return }
        falsePlaces = d.places
        rememberedUntil = fix.timestamp.addingTimeInterval(config.rememberS)
        steadySince = fix.timestamp.addingTimeInterval(-config.steadyForS)
        confirmedUntil = nil
        displacedM = nil
    }

    private mutating func accuse(_ fix: DeviceFix, from: Coord, anchor: DeviceFix) {
        assert(doubt == nil, "one doubt at a time")
        doubt = GPSDoubt(from: from, anchor: anchor, at: fix, places: falsePlaces, isUnsure: fix.timestamp < unsureUntil)
        unsureUntil = .distantPast
        displacedM = GPSPath.metres(from, fix.coord)
        confirmedUntil = fix.timestamp.addingTimeInterval(config.holdS)
        path = nil
        steadySince = nil
        sure = nil
        trail.removeAll()                                      // the old track is no place to have flown from
        addToTrail(fix)
    }

    /// The feed was stopped for a moment. A confirmed displacement is still one; everything else starts again.
    mutating func interrupt() {
        path = nil
        steadySince = nil
        movedTo = nil
        // Kept while in doubt, and while false places are known: coming back to one of them has to be seen as a leap.
        if doubt == nil, falsePlaces.isEmpty { trail.removeAll() }
    }

    private mutating func noteStep(prev: DeviceFix, fix: DeviceFix, dt: Double, before: GPSVelocity?) {
        guard let before, fix.timestamp.timeIntervalSince(before.at) <= config.steadyForS else { return }
        let start = GPSPath(from: prev.coord, before: before, for: dt)
        guard let since = steadySince, prev.timestamp.timeIntervalSince(since) >= config.steadyForS,
              start.straightDistance(to: fix) >= config.stepM, !couldHaveFlown(to: fix) else { return }
        startWatch(from: prev, fix: fix, path: start)
    }

    private func isAfterCoarse(_ prev: DeviceFix?) -> Bool { (prev?.horizontalAccuracyM ?? 0) > config.goodM }

    /// A false position often begins with a lost or flickering signal, so without the steady minute. Only a step no
    /// aircraft can make counts then, and only within two minutes: after a longer silence nobody knows how fast it flew.
    private mutating func noteUnsureStep(_ fix: DeviceFix) {
        guard let sure, fix.timestamp.timeIntervalSince(sure.timestamp) <= config.sureForS,
              !couldHaveFlown(to: fix), GPSDoubt.isOutOfReach(fix, from: sure) else { return }
        startWatch(from: sure, fix: fix)
        arrived = fix
    }

    /// It came back somewhere its last speed does not explain, or it was flying and now stands still. Perhaps a fast
    /// leg or a landing, perhaps a false position: so for a while the next step may be the way back to the true one.
    private mutating func noteUnexplained(_ fix: DeviceFix) {
        guard let sure else { return }
        let dt = fix.timestamp.timeIntervalSince(sure.timestamp), mps = max(sure.groundSpeedMps ?? 0, fix.groundSpeedMps ?? 0)
        let isLanding = dt > config.sureForS && !GPSDoubt.isAtRest(sure) && GPSDoubt.isAtRest(fix)
        if isLanding || GPSPath.metres(sure.coord, fix.coord) > 1.2 * mps * dt + config.stepM {
            unsureUntil = fix.timestamp.addingTimeInterval(config.unsureForS)
        }
    }

    private mutating func startWatch(from last: DeviceFix, fix: DeviceFix, path start: GPSPath? = nil) {
        assert(doubt == nil, "a doubted position is not watched as well")
        path = start ?? GPSPath(from: last.coord, before: GPSVelocity(mps: last.groundSpeedMps ?? 0, courseDeg: last.courseDeg ?? 0, at: last.timestamp),
                                for: fix.timestamp.timeIntervalSince(last.timestamp))
        steppedFrom = last
        arrived = nil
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
        if let arrived, let steppedFrom, !GPSDoubt.isOutOfReach(arrived, from: steppedFrom, mps: fix.groundSpeedMps) {
            path = nil                                         // the first fix had no speed: this is a jet
            return
        }
        if jumped { steppedAt = now; fixesSince = 0 }          // still leaping about, not a track
        fixesSince += 1
        guard now.timeIntervalSince(steppedAt) >= config.confirmS, fixesSince >= config.confirmFixes,
              let from = steppedFrom else { return }
        accuse(fix, from: p.nearest(to: fix), anchor: from)
    }

    /// `unknownMps`: taken when no fix carries a speed.
    private func couldHaveFlown(to fix: DeviceFix, unknownMps: Double = 0) -> Bool {
        assert(trail.count <= Self.maxTrail, "the trail is bounded")
        let mps = (trail + [fix]).compactMap(\.groundSpeedMps).max() ?? unknownMps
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
