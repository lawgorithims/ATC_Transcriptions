import Foundation

/// A position that was confirmed false, and what it takes to be believed again.
///
/// One rule: it has to leave the false track and then hold for five minutes, without another leap. A shorter way
/// back for a return that "looks right" was tried, and each one could be met by a signal that was still false.
/// Until then the position is marked doubtful, and used all the same. The pilot can end it at any time.
///
/// Nothing the position says about itself ends it: a false one can stand still at an airport for hours.
///
/// What this cannot tell, and accepts after the five minutes: a false position that leaps to a second place the
/// aircraft could have reached, or that goes on beside the true one after a gap of minutes, or one in which the aircraft turned.
struct GPSDoubt: Equatable, Sendable {
    static let holdsForS = 300.0
    /// The aircraft was flying, and the place it leapt to stands still. That is a landing nobody saw, or another
    /// false airport.
    static let holdsAtRestS = 1800.0
    /// Longer than this between good fixes is a gap.
    static let gapS = 5.0
    static let trackS = 120.0
    static let restMps = 15.0
    static let flyingMps = 43.0
    /// The aircraft may have sped up since it was last seen.
    static let leastTopMps = 130.0
    static let maxPlaces = 4
    static let placeM = 500.0

    /// How far the position stepped, north and east in metres.
    let north: Double, east: Double
    /// The last fix before the step.
    let anchor: DeviceFix
    /// The last good fix on the false track.
    private(set) var falseTrack: DeviceFix
    /// Places where a false position stood still. The latest few.
    private(set) var places: [Coord]
    private var latest: DeviceFix
    /// Seconds it has held since it left the false track; nil while it is on it.
    private(set) var heldS: Double?
    /// Where it was when that began.
    private var heldFrom: Coord
    /// The false place it stands at now.
    private var standsAt: Coord?

    /// `from`: where the aircraft should be. `places`: false ones known from before.
    init(from: Coord, anchor: DeviceFix, at fix: DeviceFix, places: [Coord] = []) {
        north = (fix.coord.lat - from.lat) * 111_320
        east = (fix.coord.lon - from.lon) * 111_320 * cos(from.lat * .pi / 180)
        self.anchor = anchor
        self.places = places
        falseTrack = fix
        latest = fix
        heldFrom = fix.coord
        notePlace(fix)
    }

    static func isAtRest(_ f: DeviceFix) -> Bool { (f.groundSpeedMps ?? 0) < restMps }
    static func isKnown(_ fix: DeviceFix, among places: [Coord]) -> Bool {
        isAtRest(fix) && places.contains { GPSPath.metres($0, fix.coord) <= placeM }
    }

    private var stepM: Double { (north * north + east * east).squareRoot() }

    /// Take the next good fix. `leapt`: the aircraft could not have flown to it from any fix of the last 22 seconds.
    /// True when the position is to be believed again.
    mutating func note(_ fix: DeviceFix, leapt: Bool) -> Bool {
        let dt = fix.timestamp.timeIntervalSince(latest.timestamp)
        guard dt > 0 else { return false }
        assert(places.count <= Self.maxPlaces, "the places are bounded")
        if heldS == nil {
            noteOnFalseTrack(fix, dt: dt, leapt: leapt)
        } else if leapt || (dt > Self.gapS && !isOnTheWay(from: latest, to: fix, dt: dt)) {
            heldS = isFalseAgain(fix) ? nil : 0                // it does not take over what the last place has earned
            heldFrom = fix.coord
        }
        latest = fix
        guard let held = heldS else {
            falseTrack = fix
            return false
        }
        heldS = held + min(dt, Self.gapS)
        // Judged by where it is, not by one reading of a speed.
        let stands = !Self.isAtRest(anchor) && GPSPath.metres(heldFrom, fix.coord) < Self.placeM
        return held + min(dt, Self.gapS) >= (stands ? Self.holdsAtRestS : Self.holdsForS)
    }

    /// Here a leap is asked of the last fix alone: a wrong yes only starts the five minutes.
    private mutating func noteOnFalseTrack(_ fix: DeviceFix, dt: Double, leapt: Bool) {
        let mps = max(latest.groundSpeedMps ?? Self.leastTopMps, fix.groundSpeedMps ?? 0)
        let leapt = leapt || (dt <= Self.gapS && GPSPath.metres(latest.coord, fix.coord)
                                > mps * 1.5 * dt + GPSPath.nearM + latest.horizontalAccuracyM + fix.horizontalAccuracyM)
        // It stood at an airport, and has flown away from there without a leap: the aircraft took off from it.
        let left = standsAt.map { (fix.groundSpeedMps ?? 0) >= Self.flyingMps && GPSPath.metres($0, fix.coord) > 5_000 } ?? false
        if left || ((leapt || dt > Self.gapS) && !isStillFalse(fix)) {
            heldS = 0
            heldFrom = fix.coord
            standsAt = nil
        } else if leapt {
            notePlace(fix)
        }
    }

    private func isOnTheWay(from f: DeviceFix, to fix: DeviceFix, dt: Double, atMost: Double = .infinity) -> Bool {
        let mps = f.groundSpeedMps ?? 0
        let track = GPSPath(from: f.coord, before: GPSVelocity(mps: mps, courseDeg: f.courseDeg ?? 0, at: f.timestamp), for: dt)
        return track.straightDistance(to: fix) <= min(Self.placeM + GPSPath.driftShare * mps * dt, atMost)
    }

    /// Off the way back again: to where the false position was, or by the same step as before.
    private func isFalseAgain(_ fix: DeviceFix) -> Bool {
        Self.isKnown(fix, among: places) || isOutOfReach(fix) || isStep(north, east, to: fix)
            || GPSPath.metres(falseTrack.coord, fix.coord) <= max(Self.placeM, min(0.25 * stepM, 10_000))
    }

    private func isStillFalse(_ fix: DeviceFix) -> Bool {
        if Self.isKnown(fix, among: places) || isOutOfReach(fix) { return true }
        if !Self.isAtRest(falseTrack), isStep(north, east, to: fix) { return true }
        let dt = fix.timestamp.timeIntervalSince(falseTrack.timestamp)
        // After two minutes without a fix, being near the old track says nothing.
        guard dt <= Self.trackS else { return false }
        return isOnTheWay(from: falseTrack, to: fix, dt: dt, atMost: max(Self.placeM, 0.5 * stepM))
    }

    static func isOutOfReach(_ fix: DeviceFix, from anchor: DeviceFix) -> Bool {
        let top = max(leastTopMps, 1.5 * max(anchor.groundSpeedMps ?? 0, fix.groundSpeedMps ?? 0))
        return GPSPath.metres(anchor.coord, fix.coord) > top * fix.timestamp.timeIntervalSince(anchor.timestamp) + 1_000
    }
    private func isOutOfReach(_ fix: DeviceFix) -> Bool { Self.isOutOfReach(fix, from: anchor) }

    /// The last two fixes are this far apart, in metres north and east.
    private func isStep(_ north: Double, _ east: Double, to fix: DeviceFix) -> Bool {
        let n = (fix.coord.lat - latest.coord.lat) * 111_320 - north
        let e = (fix.coord.lon - latest.coord.lon) * 111_320 * cos(latest.coord.lat * .pi / 180) - east
        return (n * n + e * e).squareRoot() <= min(GPSPath.nearM + 0.1 * stepM, 0.5 * stepM)
    }

    private mutating func notePlace(_ fix: DeviceFix) {
        standsAt = Self.isAtRest(fix) ? fix.coord : nil
        guard Self.isAtRest(fix), !Self.isKnown(fix, among: places) else { return }
        places.append(fix.coord)
        if places.count > Self.maxPlaces { places.removeFirst() }
        assert(places.count <= Self.maxPlaces, "the places are bounded")
    }
}
