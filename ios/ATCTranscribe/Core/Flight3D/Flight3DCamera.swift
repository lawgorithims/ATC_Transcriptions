import Foundation

// The camera: an eye tethered to the aircraft, behind it and above (chase) or high over it (above), always
// track-up. It is framed in the VISIBLE BAND of the view, the part between the opaque chrome at the top and
// the bars at the bottom, because the view itself runs under both.
//
// What must stay true here:
//
//   1. The camera never rolls. The view matrix has no roll argument, so the horizon is level in every frame
//      and only the aircraft model shows bank.
//   2. The aircraft is never moved to suit the camera. When terrain is in the way the EYE is raised and
//      re-aimed; the aircraft stays at its true position and at its place on screen.
//   3. The followed track starts at 0 as a camera default, not as a claim about the aircraft: with no course
//      the camera keeps the last track it followed and the aircraft is drawn without a nose.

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
    /// How far `followedTrackDeg` still was from the track after the last `advance`; 0 when it is there or
    /// frozen. The camera is not told the track between frames, so this is how it knows it is still turning.
    private var trackArcLeftDeg: Double

    /// Band fractions (horizon from the top, aircraft from the top) of the chase view on a wide band and on
    /// a tall one, and of the view from above, whose horizon is off screen and whose aircraft is centred.
    private static let chaseWideFraming = (horizon: 0.15, aircraft: 0.66)
    private static let chaseTallFraming = (horizon: 0.28, aircraft: 0.70)
    private static let aboveFraming = (horizon: 0.0, aircraft: 0.50)
    /// Under this an angle has arrived: an exponential return would otherwise never finish and the picture
    /// never come to rest.
    private static let settledDeg = 0.05
    /// One degree short of straight down or up, where the view matrix has no "right" left.
    private static let pitchLimitDeg = 89.0
    private static let radPerDeg = Double.pi / 180

    /// chase, rangeStepsNm[1] (10 NM), no offsets, followedTrackDeg 0 (a camera default, not a claim about
    /// the aircraft: with no course the camera keeps the last track it followed).
    init() {
        mode = .chase
        rangeNm = Self.defaultRangeNm
        yawOffsetDeg = 0
        elevationOffsetDeg = 0
        followedTrackDeg = 0
        lastTouchAtS = nil
        trackArcLeftDeg = 0
        assert(Flight3DLimits.rangeStepsNm.contains(rangeNm), "the camera starts on one of the range steps")
    }

    /// A drag orbits the eye about the aircraft: right turns the view left about it, down raises the eye.
    ///
    /// The elevation offset is bounded by the width of the elevation range, so a long drag against the stop
    /// cannot store up more than one full sweep back. A step that is not a number is asserted and ignored.
    mutating func drag(dxPt: Double, dyPt: Double, nowS: TimeInterval) {
        let finite = dxPt.isFinite && dyPt.isFinite && nowS.isFinite
        assert(finite, "a drag step and its time are numbers")
        guard finite else { return }
        let sweepDeg = Flight3DLimits.maxElevationDeg - Flight3DLimits.minElevationDeg
        yawOffsetDeg = Flight3DGeo.wrap180(yawOffsetDeg - dxPt * Flight3DLimits.dragYawDegPerPt)
        elevationOffsetDeg = min(max(elevationOffsetDeg + dyPt * Flight3DLimits.dragElevationDegPerPt, -sweepDeg), sweepDeg)
        lastTouchAtS = nowS
        assert(abs(elevationOffsetDeg) <= sweepDeg && abs(yawOffsetDeg) <= 180, "the orbit offsets stay bounded")
    }

    /// The finger lifted: the wait before the orbit returns starts now.
    mutating func endDrag(nowS: TimeInterval) {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        guard nowS.isFinite else { return }
        lastTouchAtS = nowS
    }

    /// The next step of `rangeStepsNm`, and from the last back to the first. A range that is not one of the
    /// steps moves to the first step above it.
    mutating func cycleRange() {
        let steps = Flight3DLimits.rangeStepsNm
        assert(!steps.isEmpty, "there is at least one range")
        rangeNm = steps.first { $0 > rangeNm } ?? steps.first ?? Self.defaultRangeNm
        assert(steps.contains(rangeNm), "the range is one of the steps")
    }

    mutating func toggleMode() {
        mode = mode == .chase ? .above : .chase
    }

    /// Eases followedTrackDeg toward trackDeg on the shortest arc (frozen below yawFreezeBelowKt) and returns the
    /// orbit offsets to zero after orbitReturnAfterS without a touch.
    ///
    /// No track, or a speed known to be too low for a track to mean anything, holds the followed track where
    /// it is. A speed nobody vouches for (nil) does not freeze it: the track given is still the best course
    /// there is. `dtS` is the time since the previous frame; one that is negative or not a number is asserted
    /// and taken as 0.
    mutating func advance(trackDeg: Double?, speedKt: Double?, dtS: Double, nowS: TimeInterval) {
        let valid = dtS.isFinite && dtS >= 0 && nowS.isFinite
        assert(valid, "a frame step runs forward on the caller's clock")
        guard valid else { return }
        followTrack(trackDeg, speedKt: speedKt, dtS: dtS)
        returnOrbit(dtS: dtS, nowS: nowS)
        assert(followedTrackDeg >= 0 && followedTrackDeg < 360, "the followed track is a course")
    }

    /// True while time alone will change the next frame: the view is still turning onto the track, or the
    /// orbit is on its way back.
    func isAnimating(nowS: TimeInterval) -> Bool {
        if abs(trackArcLeftDeg) >= Self.settledDeg { return true }
        guard hasOrbit else { return false }
        return orbitReturnAtS.map { nowS >= $0 } ?? true
    }

    /// lastTouchAtS + orbitReturnAfterS while an orbit offset is non-zero and that time is still ahead; else nil.
    ///
    /// The same expression `advance` compares against, so a caller that sleeps until then finds the return
    /// under way.
    func nextTimedChangeS(nowS: TimeInterval) -> TimeInterval? {
        assert(Flight3DLimits.orbitReturnAfterS > 0, "the orbit waits before it returns")
        guard hasOrbit, let atS = orbitReturnAtS, atS > nowS else { return nil }
        return atS
    }

    /// The eye is raised (never the aircraft moved) to keep minEyeClearanceM above the drawn surface. The framing
    /// fractions are applied to the visible band between the viewport's insets. nil only for a degenerate
    /// viewport (width or height under 1 pt).
    ///
    /// The eye sits `tether` from the aircraft, opposite the view direction and `elevation` above it. The
    /// pitch then puts the aircraft at its framing fraction down the screen. ⚠️ The pitch is taken from where
    /// the eye ends up, not from the elevation asked for: an eye lifted over a ridge looks down more steeply,
    /// and a pitch computed before the lift would let the aircraft slide off the bottom of the screen in
    /// exactly the terrain this view is for. With no lift the two are the same angle.
    /// An aircraft position that is not a number is asserted and answers nil.
    func solve(ownship: F3Vec3, surface: Flight3DTerrainSurface, viewport: Flight3DViewport) -> Flight3DCameraSolution? {
        // A view that has no size yet is a normal state, so it is not asserted. Written so a NaN is refused.
        let sized = viewport.widthPt >= 1 && viewport.heightPt >= 1 && viewport.widthPt.isFinite && viewport.heightPt.isFinite
        guard sized else { return nil }
        let finite = ownship.x.isFinite && ownship.y.isFinite && ownship.z.isFinite
        assert(finite, "a non-finite aircraft position must not reach the camera")
        guard finite else { return nil }

        let fovYDeg = Flight3DProjection.fovYDeg(aspect: viewport.aspect)
        let tanHalfFov = tan(fovYDeg * Self.radPerDeg / 2)
        let framing = Self.screenFraming(mode: mode, viewport: viewport)
        // The aircraft's angle below the optical axis when it sits at its fraction of the screen height.
        let belowAxisDeg = atan((2 * framing.aircraft - 1) * tanHalfFov) / Self.radPerDeg
        let wantedDeg = mode == .chase ? atan((1 - 2 * framing.horizon) * tanHalfFov) / Self.radPerDeg + belowAxisDeg
                                       : Flight3DLimits.aboveElevationDeg
        let elevationDeg = min(max(wantedDeg + elevationOffsetDeg, Flight3DLimits.minElevationDeg), Flight3DLimits.maxElevationDeg)
        let yawDeg = Flight3DGeo.wrap360(followedTrackDeg + yawOffsetDeg)

        let behindM = tetherM * cos(elevationDeg * Self.radPerDeg)
        let along = Flight3DLocalFrame.direction(trueDeg: yawDeg)
        var eye = F3Vec3(x: ownship.x - behindM * along.x, y: ownship.y - behindM * along.y,
                         z: ownship.z + tetherM * sin(elevationDeg * Self.radPerDeg))
        eye.z = max(eye.z, (surface.heightM(x: eye.x, y: eye.y) ?? surface.lowestM) + Flight3DLimits.minEyeClearanceM)
        let depressionDeg = atan2(eye.z - ownship.z, behindM) / Self.radPerDeg
        let pitchDownDeg = min(max(depressionDeg - belowAxisDeg, -Self.pitchLimitDeg), Self.pitchLimitDeg)

        let distanceM = (eye - ownship).length
        let nearM = min(max(Flight3DLimits.nearShare * distanceM, Flight3DLimits.nearMinM), Flight3DLimits.nearMaxM)
        let projection = Flight3DProjection.perspective(fovYDeg: fovYDeg, aspect: viewport.aspect, nearM: nearM,
                                                        farM: Flight3DLimits.farM)
        let view = Flight3DProjection.view(eye: eye, yawDeg: yawDeg, pitchDownDeg: pitchDownDeg)
        assert(behindM > 0 && distanceM >= behindM, "the eye stands off the aircraft by at least the tether's reach")
        assert(nearM >= Flight3DLimits.nearMinM && nearM <= Flight3DLimits.nearMaxM, "the near plane stays inside its bounds")
        return Flight3DCameraSolution(eye: eye, yawDeg: yawDeg, pitchDownDeg: pitchDownDeg, fovYDeg: fovYDeg, nearM: nearM,
                                      farM: Flight3DLimits.farM, distanceM: distanceM, viewProjection: projection * view)
    }

    /// Fractions of the VISIBLE BAND for the mode and the band's aspect: (horizon from top, aircraft from top).
    ///
    /// A band taller than it is wide puts the horizon lower, so the sky does not take a third of a phone held
    /// upright. From above the horizon is not on screen and its fraction is not used.
    static func framing(mode: Flight3DCameraMode, aspect: Double) -> (horizon: Double, aircraft: Double) {
        switch mode {
        case .above: return aboveFraming
        // Written so that an aspect that is not a number takes the tall framing.
        case .chase: return aspect >= 1 ? chaseWideFraming : chaseTallFraming
        }
    }

    /// The same two fractions as fractions of the full view height: f' = (topInset + f x band) / height, then
    /// horizon clamped to framingHorizonMin...(framingAircraftMax - framingMinGap) and aircraft to
    /// (horizon + framingMinGap)...framingAircraftMax, so the aircraft is always on screen.
    ///
    /// The clamps matter when the chrome leaves almost no band (a phone in landscape with the strips open):
    /// the aircraft then keeps a place on screen below the horizon line rather than a place in the band.
    /// A view with no height, or with a height or top inset that is not a number, is framed as if it had no
    /// insets.
    static func screenFraming(mode: Flight3DCameraMode, viewport: Flight3DViewport) -> (horizon: Double, aircraft: Double) {
        let bandPt = viewport.bandHeightPt
        let band = framing(mode: mode, aspect: viewport.widthPt / bandPt)
        var horizon = band.horizon, aircraft = band.aircraft
        if viewport.heightPt > 0 && viewport.heightPt.isFinite && viewport.topInsetPt.isFinite {
            horizon = (viewport.topInsetPt + band.horizon * bandPt) / viewport.heightPt
            aircraft = (viewport.topInsetPt + band.aircraft * bandPt) / viewport.heightPt
        }
        let horizonMax = Flight3DLimits.framingAircraftMax - Flight3DLimits.framingMinGap
        horizon = min(max(horizon, Flight3DLimits.framingHorizonMin), horizonMax)
        aircraft = min(max(aircraft, horizon + Flight3DLimits.framingMinGap), Flight3DLimits.framingAircraftMax)
        assert(horizon >= Flight3DLimits.framingHorizonMin && aircraft <= Flight3DLimits.framingAircraftMax,
               "both fractions are on screen")
        assert(aircraft - horizon >= Flight3DLimits.framingMinGap - 1.0e-12, "the aircraft is below the horizon line")
        return (horizon, aircraft)
    }

    // MARK: Parts

    private static var defaultRangeNm: Double {
        let steps = Flight3DLimits.rangeStepsNm
        return steps.count > 1 ? steps[1] : (steps.first ?? 10)
    }

    private var hasOrbit: Bool { yawOffsetDeg != 0 || elevationOffsetDeg != 0 }

    /// When the orbit starts back; nil when it was never touched (offsets set without a touch return at once).
    private var orbitReturnAtS: TimeInterval? { lastTouchAtS.map { $0 + Flight3DLimits.orbitReturnAfterS } }

    /// Eye-to-aircraft distance asked for: a share of the range, never under the chase minimum. A range that
    /// is not a positive number is asserted and taken as the default.
    private var tetherM: Double {
        let usable = rangeNm.isFinite && rangeNm > 0
        assert(usable, "the range is one of the range steps")
        let share = mode == .chase ? Flight3DLimits.chaseTetherShare : Flight3DLimits.aboveTetherShare
        return max(share * (usable ? rangeNm : Self.defaultRangeNm), Flight3DLimits.chaseMinTetherNm) * Flight3DGeo.metersPerNm
    }

    private mutating func followTrack(_ trackDeg: Double?, speedKt: Double?, dtS: Double) {
        assert(dtS >= 0 && Flight3DLimits.yawFollowEaseS > 0, "a frame step runs forward; the ease has a time constant")
        followedTrackDeg = Flight3DGeo.wrap360(followedTrackDeg.isFinite ? followedTrackDeg : 0)
        let frozen = speedKt.map { $0 < Flight3DLimits.yawFreezeBelowKt } ?? false
        guard let trackDeg, trackDeg.isFinite, !frozen else {
            trackArcLeftDeg = 0
            return
        }
        // The shortest way round: from 350 to 010 through north, never through south.
        let arcDeg = Flight3DGeo.wrap180(trackDeg - followedTrackDeg)
        guard abs(arcDeg) >= Self.settledDeg else {
            followedTrackDeg = Flight3DGeo.wrap360(trackDeg)
            trackArcLeftDeg = 0
            return
        }
        let stepDeg = arcDeg * (dtS > 0 ? 1 - exp(-dtS / Flight3DLimits.yawFollowEaseS) : 0)
        followedTrackDeg = Flight3DGeo.wrap360(followedTrackDeg + stepDeg)
        trackArcLeftDeg = arcDeg - stepDeg
        assert(abs(trackArcLeftDeg) <= abs(arcDeg), "a step toward the track never leaves more of the arc")
    }

    /// Once the wait since the last touch is over, both offsets decay toward 0 and are set to 0 when small.
    ///
    /// The decay runs for the time since the return began, not for the whole frame step: the frame that
    /// starts the return can come after a long sleep, and a full step then would jump most of the way back
    /// at once.
    private mutating func returnOrbit(dtS: Double, nowS: TimeInterval) {
        guard hasOrbit else { return }
        let dueForS = orbitReturnAtS.map { nowS - $0 } ?? dtS
        guard dueForS >= 0 else { return }
        let kept = exp(-min(dtS, dueForS) / Flight3DLimits.orbitReturnEaseS)
        assert(kept > 0 && kept <= 1, "a decay only shrinks an offset")
        yawOffsetDeg = Self.decayed(yawOffsetDeg * kept)
        elevationOffsetDeg = Self.decayed(elevationOffsetDeg * kept)
        assert(yawOffsetDeg.isFinite && elevationOffsetDeg.isFinite, "a decayed offset is still an angle")
    }

    private static func decayed(_ offsetDeg: Double) -> Double {
        abs(offsetDeg) < settledDeg ? 0 : offsetDeg
    }
}
