import Foundation

enum Flight3DCameraMode: String, Sendable { case chase, above }

struct Flight3DCameraSolution: Equatable, Sendable {
    var eye: F3Vec3
    var yawDeg: Double
    var pitchDownDeg: Double
    var fovYDeg: Double
    var nearM: Double
    var farM: Double
    var distanceM: Double                            // eye to ownship
    var viewProjection: F3Mat4
}

struct Flight3DCamera: Equatable, Sendable {
    var mode: Flight3DCameraMode
    var rangeNm: Double                              // one of Flight3DLimits.rangeStepsNm
    var yawOffsetDeg: Double
    var elevationOffsetDeg: Double
    var followedTrackDeg: Double
    var lastTouchAtS: TimeInterval?
    /// chase, rangeStepsNm[1] (10 NM), no offsets, followedTrackDeg 0 (a camera default, not a claim about
    /// the aircraft: with no course the camera keeps the last track it followed).
    init() { preconditionFailure("WP7") }
    mutating func drag(dxPt: Double, dyPt: Double, nowS: TimeInterval) { preconditionFailure("WP7") }
    mutating func endDrag(nowS: TimeInterval) { preconditionFailure("WP7") }
    mutating func cycleRange() { preconditionFailure("WP7") }
    mutating func toggleMode() { preconditionFailure("WP7") }
    /// Eases followedTrackDeg toward trackDeg on the shortest arc (frozen below yawFreezeBelowKt) and returns the
    /// orbit offsets to zero after orbitReturnAfterS without a touch.
    mutating func advance(trackDeg: Double?, speedKt: Double?, dtS: Double, nowS: TimeInterval) {
        preconditionFailure("WP7")
    }
    func isAnimating(nowS: TimeInterval) -> Bool { preconditionFailure("WP7") }
    /// lastTouchAtS + orbitReturnAfterS while an orbit offset is non-zero and that time is still ahead; else nil.
    func nextTimedChangeS(nowS: TimeInterval) -> TimeInterval? { preconditionFailure("WP7") }
    /// The eye is raised (never the aircraft moved) to keep minEyeClearanceM above the drawn surface. The framing
    /// fractions are applied to the visible band between the viewport's insets. nil only for a degenerate
    /// viewport (width or height under 1 pt).
    func solve(ownship: F3Vec3, surface: Flight3DTerrainSurface, viewport: Flight3DViewport) -> Flight3DCameraSolution? {
        preconditionFailure("WP7")
    }
    /// Fractions of the VISIBLE BAND for the mode and the band's aspect: (horizon from top, aircraft from top).
    static func framing(mode: Flight3DCameraMode, aspect: Double) -> (horizon: Double, aircraft: Double) {
        preconditionFailure("WP7")
    }
    /// The same two fractions as fractions of the full view height: f' = (topInset + f x band) / height, then
    /// horizon clamped to framingHorizonMin...(framingAircraftMax - framingMinGap) and aircraft to
    /// (horizon + framingMinGap)...framingAircraftMax, so the aircraft is always on screen.
    static func screenFraming(mode: Flight3DCameraMode, viewport: Flight3DViewport) -> (horizon: Double, aircraft: Double) {
        preconditionFailure("WP7")
    }
}
