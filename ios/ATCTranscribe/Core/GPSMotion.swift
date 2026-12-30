import Foundation

/// The last speed and course the receiver gave: what the aircraft was doing before an odd reading.
struct GPSVelocity: Equatable, Sendable {
    var mps: Double
    var courseDeg: Double
    var at: Date
}

/// Is the aircraft moving, when the receiver does not say?
///
/// ⚠️ A FIX WITHOUT A SPEED DOES NOT MEAN PARKED. A receiver on its way down sends a few coarse fixes with
/// no speed, and then nothing. Read as "parked", they left the airplane drawn as current for the whole of the
/// loss, with no age and no alert. A receiver indoors sends the same kind of fix for hours. What tells the two
/// apart is whether the position gets anywhere.
struct GPSMotion: Equatable, Sendable {
    /// nil until something has said: no speed yet, and no movement seen.
    private(set) var isMoving: Bool?
    private(set) var speedMps: Double?
    private var from: Coord?
    private var fromM = 0.0
    private var since: Date?
    private var furthestM = 0.0
    private var coarsestM = 0.0

    /// Long enough for even a slow airplane to have gone a mile.
    static let windowS = 60.0
    /// Going less than this share of what its last speed would cover, it has stopped. A tight turn covers more.
    static let stoppedShare = 0.25
    /// Below this, a stop is hard to tell from the scatter of coarse fixes, so within their accuracy is a stop.
    static let slowMps = 20.0
    /// Positions that move apart this fast, after their accuracy is taken off, are not scatter.
    static let surelyMps = 15.0

    mutating func note(_ fix: DeviceFix, movingMps: Double) {
        if let v = fix.groundSpeedMps, v.isFinite {
            speedMps = v
            isMoving = v >= movingMps
            from = nil
            return
        }
        guard let from, let since else { startWindow(fix); return }
        let elapsed = fix.timestamp.timeIntervalSince(since)
        let gone = Geo.nmBetween(from, fix.coord) * 1852
        furthestM = max(furthestM, gone)
        coarsestM = max(coarsestM, fix.horizontalAccuracyM)
        if isMoving != true, elapsed >= 10, (gone - fromM - fix.horizontalAccuracyM) / elapsed >= Self.surelyMps {
            isMoving = true
        }
        guard elapsed >= Self.windowS else { return }
        if isMoving == true {
            let v = max(speedMps ?? 0, movingMps)
            let still = furthestM <= Self.stoppedShare * v * elapsed
            if still || (v < Self.slowMps && furthestM <= coarsestM) { isMoving = false }
        }
        startWindow(fix)
    }

    private mutating func startWindow(_ fix: DeviceFix) {
        from = fix.coord
        fromM = fix.horizontalAccuracyM
        since = fix.timestamp
        furthestM = 0
        coarsestM = fix.horizontalAccuracyM
    }
}

/// The last altitude, speed and course the receiver gave, each with its time.
///
/// A coarse fix often has a place and nothing else. Taking its blanks as the truth took the airplane off the
/// approach profile, the times off the route and the storm warning off the screen, with good numbers only
/// seconds old. So a blank is filled from here, and `GPSReadout` says which numbers were.
struct GPSKnownNumbers: Equatable, Sendable {
    private(set) var altitudeM: Double?
    private(set) var verticalAccuracyM: Double?
    private(set) var altitudeAt: Date?
    private(set) var speedMps: Double?
    private(set) var speedAt: Date?
    private(set) var courseDeg: Double?
    private(set) var courseAt: Date?

    /// Past this a number says nothing about now, not even marked as the last one.
    static let keepS: TimeInterval = 600

    mutating func note(_ fix: DeviceFix, movingMps: Double) {
        if let a = fix.altitudeMSLm, a.isFinite {
            altitudeM = a
            verticalAccuracyM = fix.verticalAccuracyM
            altitudeAt = fix.timestamp
        }
        guard let v = fix.groundSpeedMps, v.isFinite else { return }
        speedMps = v
        speedAt = fix.timestamp
        if v >= movingMps, let c = fix.courseDeg, c.isFinite { courseDeg = c; courseAt = fix.timestamp }
    }

    /// The altitude, when it is no older than `limit` at `time`.
    func altitude(at time: Date, within limit: TimeInterval) -> (metres: Double, accuracyM: Double?, at: Date)? {
        guard let altitudeM, let altitudeAt, Self.fresh(altitudeAt, time, limit) else { return nil }
        return (altitudeM, verticalAccuracyM, altitudeAt)
    }

    /// `r` with its blanks filled. `time` is when its fix was made. A parked aircraft has no course and often no
    /// speed; those blanks are the truth, and stay.
    func filling(_ r: GPSReadout, at time: Date, isMoving: Bool?) -> GPSReadout {
        var out = r
        if r.altitudeFtMSL == nil, let a = altitude(at: time, within: Self.keepS) {
            out.altitudeFtMSL = a.metres * GPSReadout.mToFt
            out.oldAltitudeAt = a.at
        }
        guard isMoving == true else { return out }
        if r.groundSpeedKt == nil, let speedMps, let speedAt, Self.fresh(speedAt, time, Self.keepS) {
            out.groundSpeedKt = speedMps * GPSReadout.mpsToKt
            out.isSpeedOld = true
        }
        if r.trackDeg == nil, let courseDeg, let courseAt, Self.fresh(courseAt, time, Self.keepS) {
            out.trackDeg = courseDeg
            out.isTrackOld = true
        }
        return out
    }

    private static func fresh(_ at: Date, _ time: Date, _ limit: TimeInterval) -> Bool {
        time.timeIntervalSince(at) <= limit
    }
}
