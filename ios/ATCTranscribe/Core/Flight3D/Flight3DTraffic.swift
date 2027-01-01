import Foundation

/// There is deliberately no case and no field anywhere in the core that carries a contact's absolute altitude.
enum Flight3DTrafficVertical: Equatable, Sendable {
    case relative(differenceFt: Double)              // like-with-like difference, positive = above ownship
    case onGround
    case uncomparable                                // reports an altitude, no common reference with ours now
    case unknown                                     // reports no altitude
}

struct Flight3DContactInput: Equatable, Sendable {
    var id: String                                   // ICAO hex
    var name: String?                                // callsign or registration, as the 2D map labels it
    var callsign: String?
    var registration: String?
    var position: F3Coord
    var vertical: Flight3DTrafficVertical
    var altitudeTag: String?                         // the 2D map's own tag text, verbatim; nil unless relative
    var trackDeg: Double?
    var groundSpeedKt: Double?
    var verticalRateFpm: Double?
    var reportAtS: TimeInterval                      // when the position was reported
    var isDemo: Bool                                 // seeded contacts never age
}

enum Flight3DContactForm: Int, Sendable {
    case symbol                                      // filled dart at its height, stalk to the ground
    case hollowSymbol                                // same, outline only: older than trafficHollowAfterS
    case groundDisc                                  // on the ground
    case pole                                        // ground ring and dashed pole to the scene top; no symbol,
                                                     // no altitude number
    case ownEcho                                     // hollow, labelled OWN?
}

struct Flight3DContactState: Equatable, Sendable {
    var id: String
    var labelText: String                            // cached per contact; rebuilt on ingest and at an age step only
    var position: F3Vec3                             // drawn position (symbol centre, or ground point)
    var groundM: Double                              // drawn surface under it (lowestM when off the block)
    var form: Flight3DContactForm
    var headingDeg: Double?
    var isOld: Bool
}

struct Flight3DTrafficCounts: Equatable, Sendable {
    var inRange: Int                                 // within trafficRadiusNm, after removal of expired contacts
    var shown: Int                                   // after the maxContacts cap and identity-echo hiding
    var airborne: Int                                // shown, not on the ground
    var comparable: Int                              // shown, airborne, drawn at a height
}

struct Flight3DTrafficTracker: Sendable {
    init() { preconditionFailure("WP7") }
    /// Replaces the targets, keeping per-id easing and echo state. `ownAltitudeAnchorM` is the ownship altitude of
    /// the SAME input sample the differences were computed against; a relative contact's target height is exactly
    /// ownAltitudeAnchorM + differenceFt x 0.3048. nil anchor: every relative contact takes the pole form.
    /// A contact is HIDDEN as the pilot's own transponder only on identity AND kinematics (position, track and
    /// speed all comparable and matching); any weaker match is drawn hollow as `ownEcho`.
    mutating func ingest(_ contacts: [Flight3DContactInput], ownship: F3Coord?, ownAltitudeAnchorM: Double?,
                         ownTrackDeg: Double?, ownSpeedKt: Double?, ownTail: String?, nowS: TimeInterval) {
        preconditionFailure("WP7")
    }
    /// Writes at most maxContacts states into `out` (capacity kept), nearest first.
    mutating func states(nowS: TimeInterval, frame: Flight3DLocalFrame, surface: Flight3DTerrainSurface,
                         into out: inout [Flight3DContactState]) {
        preconditionFailure("WP7")
    }
    func isEasing(nowS: TimeInterval) -> Bool { preconditionFailure("WP7") }
    /// Earliest time at which age alone changes the picture (hollow, age text step, removal). nil when none.
    func nextTimedChangeS(nowS: TimeInterval) -> TimeInterval? { preconditionFailure("WP7") }
    var counts: Flight3DTrafficCounts { preconditionFailure("WP7") }
}
