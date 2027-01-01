import Foundation

// The pilot's own aircraft: where it is drawn, how high, which way it points and how it is shaped.
//
// What must stay true here:
//
//   1. True altitude, always. The aircraft's height is the receiver's altitude, eased toward each sample and
//      never lifted onto the terrain, clamped or projected ahead. Where that puts it under the drawn surface
//      the pose says so (`belowModel`) and the picture shows it through the ground.
//   2. Nothing is claimed that nobody reported. Without a usable course the aircraft has no heading and is
//      drawn as a shape with no nose. Without a vouched-for speed it is never declared on the ground.
//   3. The position moves by the law of the 2D map's own smoother (Core/OwnshipMotion.swift), with the same
//      four constants, so the two views fly the aircraft alike.

enum Flight3DReceiver: Int, Sendable { case none, device, stratux }

struct Flight3DOwnshipInput: Equatable, Sendable {
    var position: F3Coord?
    var altitudeMSLm: Double?                        // orthometric; nil = none
    var altitudeIsOld: Bool
    var trackDeg: Double?
    var groundSpeedKt: Double?                       // nil when nobody vouches for it
    var fixAtS: TimeInterval?
    var isLastKnown: Bool
    var integrity: Flight3DIntegrity                 // .normal when last-known: no ring on an old position
    var receiver: Flight3DReceiver
    var awareness: Flight3DAwarenessInput?           // non-nil only from the receiver that gives `altitudeMSLm`
    var awarenessMissing: Flight3DAwarenessOff       // the reason used when `awareness` is nil
}

enum Flight3DOwnshipVertical: Int, Sendable { case airborne, onGround, belowModel, noAltitude }

struct Flight3DOwnshipPose: Equatable, Sendable {
    var coord: F3Coord
    var position: F3Vec3                             // z = the TRUE eased altitude; never lifted or clamped. With
                                                     // noAltitude only: z = drawn surface (lowestM off the block)
    var altitudeM: Double?                           // nil in noAltitude
    var surfaceM: Double?                            // drawn surface under the aircraft
    var headingDeg: Double?                          // drawn nose direction, TRUE. nil until a usable course has
                                                     // been seen: the aircraft is then drawn non-directional
    var bankDeg: Double                              // positive = right wing down; estimated; 0 when synthesis is
                                                     // off or headingDeg is nil
    var vertical: Flight3DOwnshipVertical
    var onGround: Bool                               // slow AND near the drawn surface, with hysteresis; a missing
                                                     // speed never sets it
    var integrity: Flight3DIntegrity
    var isLastKnown: Bool
}

/// Turns the receiver's samples into the pose drawn each frame.
///
/// Position: the last fix, carried along the reported track for at most `ownshipMaxExtrapolationS` (only at
/// `ownshipMinExtrapolationKt` or more, and never from a last-known position), and the drawn point closing on
/// that estimate exponentially. Altitude, heading and bank close on their targets the same way and are never
/// projected ahead.
///
/// ⚠️ Every ease advances by the time since the previous `pose`, as the 2D smoother advances by the time
/// since it was last asked. Stepped at the same instants the two then draw the aircraft at the same place;
/// an ease on any other clock (the time since the fix arrived, say) is a different law, and the two views
/// would disagree for the length of every correction.
///
/// ⚠️ `onGround` starts false and only a speed somebody vouches for can set it. The feed sends no speed
/// whenever the integrity monitor doubts the fix, and a dip in flight must not switch the terrain colouring
/// off or tag the aircraft `SFC`.
struct Flight3DOwnshipFilter: Sendable {
    /// Closer than this to its target a drawn value is there: the exponential approach would otherwise never
    /// arrive and the picture never come to rest. A tenth of a metre and a twentieth of a degree are both
    /// far under a pixel.
    private static let settledM = 0.1
    private static let settledDeg = 0.05
    /// Two fixes closer in time than the first give a turn rate that is mostly noise; further apart than the
    /// second they say nothing about the turn being flown now.
    private static let turnMinFixGapS = 0.2
    private static let turnMaxFixGapS = 3.0
    private static let gravityMps2 = 9.80665
    private static let mpsPerKt = Flight3DGeo.metersPerNm / 3_600
    private static let secondsPerHour = 3_600.0
    private static let degPerRad = 180 / Double.pi

    private let synthesiseBank: Bool
    /// The newest input sample (the altitude anchor for traffic).
    private(set) var latest: Flight3DOwnshipInput?
    private var fix: F3Coord?
    private var fixArrivedS: TimeInterval = 0
    private var shown: F3Coord?
    private var poseAtS: TimeInterval?
    private var altitudeShownM: Double?
    private var headingTargetDeg: Double?
    private var headingShownDeg: Double?
    private var turnTrackDeg: Double?                // track and time of the fix the turn rate is measured from
    private var turnFixAtS: TimeInterval?
    private var turnFixArrivedS: TimeInterval = 0
    private var bankRawDeg = 0.0                     // the bank the last two fixes imply, before the gates
    private var bankShownDeg = 0.0
    private var onGround = false

    init() {
        self.init(synthesiseBank: Flight3DLimits.synthesiseBank)
    }

    /// `synthesiseBank` false: the model flies wings level. The app always takes the constant in
    /// `Flight3DLimits`; this initialiser exists so that a test can hold the off state to its promise.
    init(synthesiseBank: Bool) {
        self.synthesiseBank = synthesiseBank
    }

    /// Takes one sample. The fix's clock restarts only when the POSITION changed: the app re-sends the same
    /// fix with every unrelated change, and restarting then would pull the aircraft back to it. Track and
    /// speed are always replaced. A sample without a position keeps the last one. A position or a time that
    /// is not a number is asserted and ignored.
    mutating func ingest(_ input: Flight3DOwnshipInput, nowS: TimeInterval) {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        guard nowS.isFinite else { return }
        latest = input
        if let position = input.position {
            let finite = position.latDeg.isFinite && position.lonDeg.isFinite
            assert(finite, "a non-finite fix must not reach the filter")
            if finite, position != fix {
                fix = position
                fixArrivedS = nowS
            }
        }
        noteCourse(input)
        noteTurn(input, nowS: nowS)
        assert(fix != nil || input.position == nil, "a sample with a position leaves the filter with a fix")
    }

    /// nil until there has been a position.
    ///
    /// Advances every drawn value to `nowS` and decides the ground state, which needs the drawn surface under
    /// the aircraft. A time that is not a number is asserted and answers nil.
    mutating func pose(nowS: TimeInterval, frame: Flight3DLocalFrame, surface: Flight3DTerrainSurface) -> Flight3DOwnshipPose? {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        guard nowS.isFinite, let input = latest, let coord = advancedCoord(nowS: nowS) else { return nil }
        let dtS = poseAtS.map { max(nowS - $0, 0) } ?? 0
        shown = coord
        poseAtS = nowS
        advanceAltitude(sampleM: Self.altitudeSampleM(input), dtS: dtS)
        advanceAttitude(nowS: nowS, dtS: dtS)

        let ground = frame.world(coord, altitudeM: 0)
        let surfaceM = surface.heightM(x: ground.x, y: ground.y)
        updateGround(speedKt: Self.finite(input.groundSpeedKt), surfaceM: surfaceM)
        let vertical: Flight3DOwnshipVertical
        if let altitudeM = altitudeShownM {
            let below = surfaceM.map { altitudeM < $0 } ?? false
            vertical = below ? .belowModel : (onGround ? .onGround : .airborne)
        } else {
            vertical = .noAltitude
        }
        let pose = Flight3DOwnshipPose(
            coord: coord, position: F3Vec3(x: ground.x, y: ground.y, z: altitudeShownM ?? surfaceM ?? surface.lowestM),
            altitudeM: altitudeShownM, surfaceM: surfaceM, headingDeg: headingShownDeg,
            bankDeg: headingShownDeg == nil ? 0 : bankShownDeg, vertical: vertical, onGround: onGround,
            integrity: input.integrity, isLastKnown: input.isLastKnown)
        assert(pose.position.z.isFinite && abs(pose.bankDeg) <= Flight3DLimits.bankMaxDeg, "a pose is drawable")
        assert(pose.altitudeM == nil || pose.position.z == pose.altitudeM, "the aircraft is drawn at its true altitude")
        return pose
    }

    /// Smoothed geographic position now (for re-anchoring and traffic ranking).
    ///
    /// What `pose` would return at `nowS`, without storing it. nil until there has been a position.
    func coordinate(nowS: TimeInterval) -> F3Coord? {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        guard nowS.isFinite else { return shown ?? fix }
        return advancedCoord(nowS: nowS)
    }

    /// True while time alone will change the next pose: the fix is still being carried along its track, or a
    /// drawn value has not reached its target. False before the first pose, which snaps to everything.
    func isAnimating(nowS: TimeInterval) -> Bool {
        assert(nowS.isFinite, "time is a number on the caller's clock")
        guard nowS.isFinite, let input = latest, let shown, let target = target(nowS: nowS) else { return false }
        assert(poseAtS != nil, "a drawn position has the time it was drawn at")
        if drift() != nil && nowS - fixArrivedS < Flight3DLimits.ownshipMaxExtrapolationS { return true }
        if Flight3DGeo.distanceNm(shown, target) * Flight3DGeo.metersPerNm >= Self.settledM { return true }
        if let sampleM = Self.altitudeSampleM(input), let shownM = altitudeShownM, abs(sampleM - shownM) >= Self.settledM {
            return true
        }
        if let targetDeg = headingTargetDeg, let shownDeg = headingShownDeg,
           abs(Flight3DGeo.wrap180(targetDeg - shownDeg)) >= Self.settledDeg {
            return true
        }
        // A bank still held on a fresh fix counts as well: when that fix goes stale the wings must level, and
        // nothing else would ask for the frames that show it.
        let bankTarget = bankTargetDeg(nowS: nowS)
        return bankTarget != 0 || abs(bankTarget - bankShownDeg) >= Self.settledDeg
    }

    // MARK: Position

    /// The track and speed the fix may be carried along, when there are any worth trusting.
    private func drift() -> (trackDeg: Double, speedKt: Double)? {
        guard let input = latest, input.position != nil, !input.isLastKnown,
              let trackDeg = Self.finite(input.trackDeg), let speedKt = Self.finite(input.groundSpeedKt),
              speedKt >= Flight3DLimits.ownshipMinExtrapolationKt else { return nil }
        return (trackDeg, speedKt)
    }

    /// Where the last fix implies the aircraft is now: the fix itself, or the fix carried along its track for
    /// the time since it arrived, capped at `ownshipMaxExtrapolationS`. A vector is evidence about the near
    /// future only; after a lost signal the aircraft must not fly on across the picture.
    private func target(nowS: TimeInterval) -> F3Coord? {
        guard let fix else { return nil }
        let ageS = nowS - fixArrivedS
        guard let drift = drift(), ageS > 0 else { return fix }
        let carriedS = min(ageS, Flight3DLimits.ownshipMaxExtrapolationS)
        assert(carriedS > 0 && carriedS <= Flight3DLimits.ownshipMaxExtrapolationS, "the fix is carried no further than the cap")
        assert(drift.speedKt >= Flight3DLimits.ownshipMinExtrapolationKt, "a slow fix is not carried at all")
        return Flight3DGeo.destination(from: fix, bearingDeg: drift.trackDeg,
                                       distanceNm: drift.speedKt * carriedS / Self.secondsPerHour)
    }

    /// The drawn position at `nowS`: the target at once on the first pose or across a gap of `ownshipSnapNm`
    /// (a different place, not a correction), otherwise the gap closed by 1 - exp(-dt / ownshipEaseS).
    private func advancedCoord(nowS: TimeInterval) -> F3Coord? {
        guard let target = target(nowS: nowS) else { return nil }
        guard let current = shown, let lastS = poseAtS else { return target }
        let gapNm = Flight3DGeo.distanceNm(current, target)
        if gapNm >= Flight3DLimits.ownshipSnapNm || gapNm * Flight3DGeo.metersPerNm < Self.settledM { return target }
        let closed = Self.closed(dtS: max(nowS - lastS, 0), easeS: Flight3DLimits.ownshipEaseS)
        assert(closed >= 0 && closed <= 1, "a step closes part of the gap, never more than all of it")
        assert(gapNm < Flight3DLimits.ownshipSnapNm, "a gap this wide was snapped, not eased")
        guard closed > 0 else { return current }
        return Flight3DGeo.destination(from: current, bearingDeg: Flight3DGeo.bearingDeg(from: current, to: target),
                                       distanceNm: gapNm * closed)
    }

    // MARK: Altitude and ground

    /// The altitude the aircraft may be drawn at; nil when there is none to trust (none given, an old one, or
    /// a last-known position, whose altitude is as old as the position).
    private static func altitudeSampleM(_ input: Flight3DOwnshipInput) -> Double? {
        assert(input.altitudeMSLm?.isFinite ?? true, "an altitude is a number or absent")
        guard !input.altitudeIsOld, !input.isLastKnown else { return nil }
        return finite(input.altitudeMSLm)
    }

    /// Eases toward the sample; takes it at once when it is the first or differs by more than `altitudeSnapM`.
    /// ⚠️ Toward the sample and no further: a climb rate is never applied, because a height projected ahead is
    /// a height nobody measured.
    private mutating func advanceAltitude(sampleM: Double?, dtS: Double) {
        assert(dtS >= 0 && (sampleM?.isFinite ?? true), "a frame step runs forward; a sample is a number or absent")
        guard let sampleM else {
            altitudeShownM = nil
            return
        }
        guard let shownM = altitudeShownM, abs(sampleM - shownM) <= Flight3DLimits.altitudeSnapM else {
            altitudeShownM = sampleM
            return
        }
        let next = shownM + (sampleM - shownM) * Self.closed(dtS: dtS, easeS: Flight3DLimits.altitudeEaseS)
        altitudeShownM = abs(sampleM - next) < Self.settledM ? sampleM : next
        assert(abs(sampleM - (altitudeShownM ?? sampleM)) <= abs(sampleM - shownM), "an ease never moves away from its sample")
    }

    /// On the ground = slow AND close to the drawn surface; leaving it takes a clearly higher speed or a
    /// clearly greater height, so the state does not flicker at either threshold.
    ///
    /// A missing speed decides nothing by itself. Height alone can still END the ground state (nothing on the
    /// ground is 90 m above it), but never begin it: a hover or a strong headwind is flight.
    private mutating func updateGround(speedKt: Double?, surfaceM: Double?) {
        assert((speedKt?.isFinite ?? true) && (surfaceM?.isFinite ?? true), "a speed and a surface are numbers or absent")
        var aboveM: Double?
        if let altitudeM = altitudeShownM, let surfaceM { aboveM = altitudeM - surfaceM }
        if onGround {
            let fast = speedKt.map { $0 >= Flight3DLimits.groundExitAtOrAboveKt } ?? false
            let high = aboveM.map { $0 > Flight3DLimits.groundExitAboveSurfaceM } ?? false
            if fast || high { onGround = false }
        } else if let speedKt, let aboveM {
            onGround = speedKt < Flight3DLimits.groundEnterBelowKt && aboveM <= Flight3DLimits.groundMaxAboveSurfaceM
        }
        assert(!onGround || speedKt == nil || (speedKt ?? 0) < Flight3DLimits.groundExitAtOrAboveKt,
               "nothing at flying speed is on the ground")
    }

    // MARK: Heading and bank

    /// A course worth pointing the nose along: a track, at a speed that is not known to be too low for a
    /// track to mean anything. Until the first one the heading stays nil; after it the last one is held.
    private mutating func noteCourse(_ input: Flight3DOwnshipInput) {
        guard let trackDeg = Self.finite(input.trackDeg) else { return }
        if let speedKt = Self.finite(input.groundSpeedKt), speedKt < Flight3DLimits.yawFreezeBelowKt { return }
        headingTargetDeg = Flight3DGeo.wrap360(trackDeg)
        if headingShownDeg == nil { headingShownDeg = headingTargetDeg }
    }

    /// The bank a coordinated turn at this speed and turn rate would need, from the change of track between
    /// two fixes: atan(V x rate / g). An estimate of the turn being flown, not a measurement of attitude,
    /// which is why the screen says so wherever it is shown.
    private mutating func noteTurn(_ input: Flight3DOwnshipInput, nowS: TimeInterval) {
        assert(nowS.isFinite && Self.turnMinFixGapS < Self.turnMaxFixGapS, "a fix arrives at a time; the gap window is not empty")
        guard let fixAtS = Self.finite(input.fixAtS), fixAtS != turnFixAtS else { return }
        var rawDeg = 0.0
        if let trackDeg = Self.finite(input.trackDeg), let lastTrackDeg = turnTrackDeg, let lastAtS = turnFixAtS {
            let gapS = fixAtS - lastAtS
            // Too close to measure: keep the older fix as the reference, so the next one has a longer base.
            if gapS >= 0 && gapS < Self.turnMinFixGapS { return }
            if gapS > 0 && gapS <= Self.turnMaxFixGapS, let speedKt = Self.finite(input.groundSpeedKt) {
                let rateRadPerS = Flight3DGeo.wrap180(trackDeg - lastTrackDeg) / gapS / Self.degPerRad
                let bankDeg = atan(speedKt * Self.mpsPerKt * rateRadPerS / Self.gravityMps2) * Self.degPerRad
                rawDeg = min(max(bankDeg, -Flight3DLimits.bankMaxDeg), Flight3DLimits.bankMaxDeg)
            }
        }
        turnTrackDeg = Self.finite(input.trackDeg)
        turnFixAtS = fixAtS
        turnFixArrivedS = nowS
        bankRawDeg = rawDeg
        assert(abs(bankRawDeg) <= Flight3DLimits.bankMaxDeg, "the estimated bank stays inside its bound")
    }

    /// The bank to ease toward now. Wings level whenever the estimate has nothing to stand on: synthesis off,
    /// no heading to bank about, a last-known position, a speed that is missing or too low for the formula,
    /// or a fix that arrived more than `bankMaxFixAgeS` ago.
    private func bankTargetDeg(nowS: TimeInterval) -> Double {
        guard synthesiseBank, headingShownDeg != nil, let input = latest, !input.isLastKnown,
              let speedKt = Self.finite(input.groundSpeedKt), speedKt >= Flight3DLimits.bankMinSpeedKt,
              nowS - turnFixArrivedS <= Flight3DLimits.bankMaxFixAgeS else { return 0 }
        return bankRawDeg
    }

    private mutating func advanceAttitude(nowS: TimeInterval, dtS: Double) {
        assert(dtS >= 0 && nowS.isFinite, "a frame step runs forward on the caller's clock")
        if let targetDeg = headingTargetDeg, let shownDeg = headingShownDeg {
            // The shortest way round: from 350 to 010 through north, never through south.
            let arcDeg = Flight3DGeo.wrap180(targetDeg - shownDeg)
            let step = arcDeg * Self.closed(dtS: dtS, easeS: Flight3DLimits.headingEaseS)
            headingShownDeg = abs(arcDeg) < Self.settledDeg ? targetDeg : Flight3DGeo.wrap360(shownDeg + step)
        }
        let targetDeg = bankTargetDeg(nowS: nowS)
        let next = bankShownDeg + (targetDeg - bankShownDeg) * Self.closed(dtS: dtS, easeS: Flight3DLimits.bankEaseS)
        bankShownDeg = abs(targetDeg - next) < Self.settledDeg ? targetDeg : next
        assert(abs(bankShownDeg) <= Flight3DLimits.bankMaxDeg, "an eased bank stays between its targets")
    }

    /// The share of a gap an exponential approach closes in `dtS`: the same at any frame rate.
    private static func closed(dtS: Double, easeS: Double) -> Double {
        assert(easeS > 0 && dtS >= 0, "an ease has a positive time constant and runs forward")
        guard dtS > 0, easeS > 0 else { return 0 }
        return 1 - exp(-dtS / easeS)
    }

    private static func finite(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite ? $0 : nil }
    }
}

/// World-space glyph geometry appended to dynamic arrays. Returns false, appending nothing, when the caps of
/// Flight3DLimits.maxDynamicVertices / maxDynamicIndices would be passed.
///
/// Every glyph is flat-shaded: vertices are not shared between triangles, and each triangle takes one
/// brightness from the angle between its face and the terrain's light, so a glyph a few pixels across still
/// reads as a solid. All are drawn double-sided. A position or size that is not a positive finite number is
/// asserted, appends nothing and returns true: there was nothing to draw, which is not a full buffer.
enum Flight3DGlyphs {
    /// The most points `outline` writes: the aircraft's twelve corners and the first again.
    static let maxOutlinePoints = 13

    /// Toward the light, unit length: the terrain's own (Flight3DTerrainBuilder), so glyph and ground are lit
    /// from one side.
    private static let lightDirection = F3Vec3(x: -0.5, y: 0.5, z: 0.7071)
    /// A face edge-on to the light keeps this much of its colour; one facing it (or facing away: the glyphs
    /// are double-sided) keeps all of it.
    private static let shadeAmbient = 0.70
    private static let shadeDiffuse = 0.30
    private static let octahedronRadius = 0.35       // in spans
    private static let discSides = 12

    /// Model axes: +y nose, +x right wing, +z up, unit wingspan. world = position + Rz(-heading) Ry(bank) (spanM x p).
    /// nil heading: the non-directional octahedron of `appendDart` at this span (no course is claimed).
    static func appendAircraft(position: F3Vec3, headingDeg: Double?, bankDeg: Double, spanM: Double,
                               color: Flight3DColor, vertices: inout [Float], indices: inout [UInt32]) -> Bool {
        guard let headingDeg else {
            return appendDart(position: position, headingDeg: nil, spanM: spanM, color: color,
                              vertices: &vertices, indices: &indices)
        }
        let valid = isPlaceable(position, sizeM: spanM) && headingDeg.isFinite && bankDeg.isFinite
        assert(valid, "a glyph has a finite place, a positive size and finite angles")
        guard valid else { return true }
        let placed = Placement(position: position, headingDeg: headingDeg, bankDeg: bankDeg, spanM: spanM)
        return append(aircraftModel, placed: placed, color: color, vertices: &vertices, indices: &indices)
    }

    /// A flat arrowhead with a fin, nose along `headingDeg`. nil heading: an octahedron, the same from every
    /// side, because a contact that reports no track must not be drawn pointing anywhere.
    static func appendDart(position: F3Vec3, headingDeg: Double?, spanM: Double, color: Flight3DColor,
                           vertices: inout [Float], indices: inout [UInt32]) -> Bool {
        let valid = isPlaceable(position, sizeM: spanM) && (headingDeg?.isFinite ?? true)
        assert(valid, "a glyph has a finite place, a positive size and a finite heading")
        guard valid else { return true }
        let placed = Placement(position: position, headingDeg: headingDeg ?? 0, bankDeg: 0, spanM: spanM)
        return append(headingDeg == nil ? octahedronModel : dartModel, placed: placed, color: color,
                      vertices: &vertices, indices: &indices)
    }

    /// A flat twelve-sided disc lying level at `centre`.
    static func appendDisc(centre: F3Vec3, radiusM: Double, color: Flight3DColor,
                           vertices: inout [Float], indices: inout [UInt32]) -> Bool {
        let valid = isPlaceable(centre, sizeM: radiusM)
        assert(valid, "a disc has a finite centre and a positive radius")
        guard valid else { return true }
        let room = fits(vertexCount: discSides + 1, indexCount: 3 * discSides, vertices: vertices, indices: indices)
        guard room else { return false }
        let base = UInt32(vertices.count / Flight3DLimits.vertexFloats)
        let shaded = color.scaled(Float(shadeAmbient + shadeDiffuse * abs(lightDirection.z)))
        put(centre, shaded, into: &vertices)
        for side in 0 ..< discSides {
            let angle = 2 * Double.pi * Double(side) / Double(discSides)
            put(F3Vec3(x: centre.x + radiusM * cos(angle), y: centre.y + radiusM * sin(angle), z: centre.z), shaded,
                into: &vertices)
            indices.append(base)
            indices.append(base + 1 + UInt32(side))
            indices.append(base + 1 + UInt32((side + 1) % discSides))
        }
        assert(vertices.count % Flight3DLimits.vertexFloats == 0, "whole vertices were written")
        return true
    }

    /// spanPt x distanceM x 2 tan(fovY/2) / viewHeightPt, floored at minSpanM.
    ///
    /// The span in metres that covers `spanPt` view points at that distance, so a glyph keeps its size on
    /// screen; the floor keeps it from shrinking below a real aircraft close to the eye. A view with no
    /// height, or an argument that is not a number, gives the floor.
    static func spanM(spanPt: Double, distanceM: Double, fovYDeg: Double, viewHeightPt: Double, minSpanM: Double) -> Double {
        assert(minSpanM > 0 && minSpanM.isFinite, "a glyph has a smallest size")
        let raw = spanPt * distanceM * 2 * tan(fovYDeg * .pi / 360) / viewHeightPt
        guard viewHeightPt > 0, raw.isFinite, raw > minSpanM else { return minSpanM }
        assert(raw > 0, "a span above a positive floor is positive")
        return raw
    }

    /// Closed outline of the aircraft or dart in world space (for hollow forms), written into `out`. nil heading:
    /// the octahedron's horizontal square, which claims no direction.
    ///
    /// `out` is emptied first (capacity kept) and receives at most `maxOutlinePoints` points. ⚠️ The last
    /// point IS the first again: a caller joins each point to the next and must not add a closing segment.
    /// The bank applies to the aircraft only, as in `appendAircraft`. Arguments that are not drawable are
    /// asserted and leave `out` empty.
    static func outline(position: F3Vec3, headingDeg: Double?, bankDeg: Double, spanM: Double, aircraft: Bool,
                        into out: inout [F3Vec3]) {
        out.removeAll(keepingCapacity: true)
        let valid = isPlaceable(position, sizeM: spanM) && (headingDeg?.isFinite ?? true) && bankDeg.isFinite
        assert(valid, "an outline has a finite place, a positive size and finite angles")
        guard valid else { return }
        let model = headingDeg == nil ? squareOutline : (aircraft ? aircraftOutline : dartOutline)
        let placed = Placement(position: position, headingDeg: headingDeg ?? 0,
                               bankDeg: aircraft && headingDeg != nil ? bankDeg : 0, spanM: spanM)
        for point in model { out.append(placed.world(point)) }
        assert(out.count <= maxOutlinePoints && out.first == out.last, "a closed outline within its cap")
    }

    // MARK: Models (unit span, +y nose, +x right wing, +z up; three points a triangle)

    private static func p(_ x: Double, _ y: Double, _ z: Double) -> F3Vec3 { F3Vec3(x: x, y: y, z: z) }

    /// A slim fuselage (an octahedron stretched nose to tail), a swept wing, a tailplane and a fin.
    private static let aircraftModel: [F3Vec3] = {
        let nose = p(0, 0.5, 0), tail = p(0, -0.5, 0), top = p(0, 0.05, 0.07), bottom = p(0, 0.05, -0.05)
        let left = p(-0.06, 0.05, 0), right = p(0.06, 0.05, 0)
        let leftTip = p(-0.5, 0.02, 0), rightTip = p(0.5, 0.02, 0)
        return [
            nose, top, right, nose, right, bottom, nose, bottom, left, nose, left, top,
            tail, right, top, tail, bottom, right, tail, left, bottom, tail, top, left,
            leftTip, rightTip, p(0, 0.22, 0), leftTip, p(0, -0.02, 0), rightTip,
            p(-0.18, -0.48, 0), p(0.18, -0.48, 0), p(0, -0.30, 0),
            p(0, -0.48, 0), p(0, -0.30, 0), p(0, -0.48, 0.16),
        ]
    }()

    private static let dartModel: [F3Vec3] = [
        p(0, 0.5, 0), p(-0.35, -0.5, 0), p(0.35, -0.5, 0),
        p(0, -0.5, 0), p(0, 0, 0), p(0, -0.5, 0.25),
    ]

    /// ⚠️ Its six corners must stay a set that a quarter turn about the vertical maps onto itself: that is
    /// what makes the shape say nothing about direction.
    private static let octahedronModel: [F3Vec3] = {
        let r = octahedronRadius
        let east = p(r, 0, 0), west = p(-r, 0, 0), north = p(0, r, 0), south = p(0, -r, 0), up = p(0, 0, r), down = p(0, 0, -r)
        return [
            up, east, north, up, north, west, up, west, south, up, south, east,
            down, north, east, down, west, north, down, south, west, down, east, south,
        ]
    }()

    /// The aircraft seen from above, nose first, clockwise, closed.
    private static let aircraftOutline: [F3Vec3] = [
        p(0, 0.5, 0), p(0.04, 0.20, 0), p(0.5, 0.02, 0), p(0.04, -0.02, 0), p(0.02, -0.32, 0), p(0.18, -0.48, 0),
        p(0, -0.5, 0), p(-0.18, -0.48, 0), p(-0.02, -0.32, 0), p(-0.04, -0.02, 0), p(-0.5, 0.02, 0), p(-0.04, 0.20, 0),
        p(0, 0.5, 0),
    ]

    private static let dartOutline: [F3Vec3] = [
        p(0, 0.5, 0), p(0.35, -0.5, 0), p(-0.35, -0.5, 0), p(0, 0.5, 0),
    ]

    private static let squareOutline: [F3Vec3] = [
        p(0, octahedronRadius, 0), p(octahedronRadius, 0, 0), p(0, -octahedronRadius, 0), p(-octahedronRadius, 0, 0),
        p(0, octahedronRadius, 0),
    ]

    // MARK: Writing

    /// Where a model stands in the world: scaled to its span, banked about its nose, turned to its heading.
    private struct Placement {
        let origin: F3Vec3
        let spanM: Double
        let sinHeading: Double
        let cosHeading: Double
        let sinBank: Double
        let cosBank: Double

        init(position: F3Vec3, headingDeg: Double, bankDeg: Double, spanM: Double) {
            assert(headingDeg.isFinite && bankDeg.isFinite && spanM > 0, "the callers place nothing they have not checked")
            origin = position
            self.spanM = spanM
            sinHeading = sin(headingDeg * .pi / 180)
            cosHeading = cos(headingDeg * .pi / 180)
            sinBank = sin(bankDeg * .pi / 180)
            cosBank = cos(bankDeg * .pi / 180)
        }

        /// position + Rz(-heading) Ry(bank) (spanM x p). A positive bank turns +x (the right wing) toward -z
        /// (down); a heading of 090 turns +y (the nose) to +x (east).
        func world(_ model: F3Vec3) -> F3Vec3 {
            let x = (model.x * cosBank + model.z * sinBank) * spanM
            let y = model.y * spanM
            let z = (model.z * cosBank - model.x * sinBank) * spanM
            return F3Vec3(x: origin.x + x * cosHeading + y * sinHeading, y: origin.y - x * sinHeading + y * cosHeading,
                          z: origin.z + z)
        }
    }

    private static func isPlaceable(_ position: F3Vec3, sizeM: Double) -> Bool {
        position.x.isFinite && position.y.isFinite && position.z.isFinite && sizeM.isFinite && sizeM > 0
    }

    /// Room for this many more vertices and indices under the dynamic caps. A vertex array that does not hold
    /// whole vertices is asserted and treated as full.
    private static func fits(vertexCount: Int, indexCount: Int, vertices: [Float], indices: [UInt32]) -> Bool {
        let aligned = vertices.count % Flight3DLimits.vertexFloats == 0
        assert(aligned, "the vertex array holds whole vertices")
        assert(vertexCount > 0 && indexCount > 0, "a glyph has something to write")
        let floats = Flight3DLimits.vertexFloats
        return aligned && vertices.count + vertexCount * floats <= Flight3DLimits.maxDynamicVertices * floats
            && indices.count + indexCount <= Flight3DLimits.maxDynamicIndices
    }

    /// Writes a model's triangles, each with its own three vertices and one brightness. All or nothing.
    private static func append(_ model: [F3Vec3], placed: Placement, color: Flight3DColor,
                               vertices: inout [Float], indices: inout [UInt32]) -> Bool {
        assert(model.count % 3 == 0 && !model.isEmpty, "a model is whole triangles")
        guard fits(vertexCount: model.count, indexCount: model.count, vertices: vertices, indices: indices) else { return false }
        let base = UInt32(vertices.count / Flight3DLimits.vertexFloats)
        for first in stride(from: 0, to: model.count - 2, by: 3) {
            let a = placed.world(model[first]), b = placed.world(model[first + 1]), c = placed.world(model[first + 2])
            let lit = (b - a).cross(c - a).normalized().map { abs($0.dot(lightDirection)) } ?? 0
            let shaded = color.scaled(Float(shadeAmbient + shadeDiffuse * lit))
            put(a, shaded, into: &vertices)
            put(b, shaded, into: &vertices)
            put(c, shaded, into: &vertices)
        }
        for offset in 0 ..< model.count { indices.append(base + UInt32(offset)) }
        assert(vertices.count % Flight3DLimits.vertexFloats == 0, "whole vertices were written")
        return true
    }

    /// One vertex: x y z r g b a aux, narrowed to Float here and nowhere earlier. `aux` is the terrain's own
    /// channel and is 0 on everything else.
    private static func put(_ point: F3Vec3, _ color: Flight3DColor, into vertices: inout [Float]) {
        vertices.append(Float(point.x))
        vertices.append(Float(point.y))
        vertices.append(Float(point.z))
        vertices.append(color.r)
        vertices.append(color.g)
        vertices.append(color.b)
        vertices.append(color.a)
        vertices.append(0)
    }
}
