import Foundation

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

struct Flight3DOwnshipFilter: Sendable {
    init() { preconditionFailure("WP7") }
    mutating func ingest(_ input: Flight3DOwnshipInput, nowS: TimeInterval) { preconditionFailure("WP7") }
    /// nil until there has been a position.
    mutating func pose(nowS: TimeInterval, frame: Flight3DLocalFrame, surface: Flight3DTerrainSurface) -> Flight3DOwnshipPose? {
        preconditionFailure("WP7")
    }
    /// Smoothed geographic position now (for re-anchoring and traffic ranking).
    func coordinate(nowS: TimeInterval) -> F3Coord? { preconditionFailure("WP7") }
    func isAnimating(nowS: TimeInterval) -> Bool { preconditionFailure("WP7") }
    /// The newest input sample (the altitude anchor for traffic).
    var latest: Flight3DOwnshipInput? { preconditionFailure("WP7") }
}

/// World-space glyph geometry appended to dynamic arrays. Returns false, appending nothing, when the caps of
/// Flight3DLimits.maxDynamicVertices / maxDynamicIndices would be passed.
enum Flight3DGlyphs {
    /// Model axes: +y nose, +x right wing, +z up, unit wingspan. world = position + Rz(-heading) Ry(bank) (spanM x p).
    /// nil heading: the non-directional octahedron of `appendDart` at this span (no course is claimed).
    static func appendAircraft(position: F3Vec3, headingDeg: Double?, bankDeg: Double, spanM: Double,
                               color: Flight3DColor, vertices: inout [Float], indices: inout [UInt32]) -> Bool {
        preconditionFailure("WP7")
    }
    static func appendDart(position: F3Vec3, headingDeg: Double?, spanM: Double, color: Flight3DColor,
                           vertices: inout [Float], indices: inout [UInt32]) -> Bool {
        preconditionFailure("WP7")
    }
    static func appendDisc(centre: F3Vec3, radiusM: Double, color: Flight3DColor,
                           vertices: inout [Float], indices: inout [UInt32]) -> Bool {
        preconditionFailure("WP7")
    }
    /// spanPt x distanceM x 2 tan(fovY/2) / viewHeightPt, floored at minSpanM.
    static func spanM(spanPt: Double, distanceM: Double, fovYDeg: Double, viewHeightPt: Double, minSpanM: Double) -> Double {
        preconditionFailure("WP7")
    }
    /// Closed outline of the aircraft or dart in world space (for hollow forms), written into `out`. nil heading:
    /// the octahedron's horizontal square, which claims no direction.
    static func outline(position: F3Vec3, headingDeg: Double?, bankDeg: Double, spanM: Double, aircraft: Bool,
                        into out: inout [F3Vec3]) {
        preconditionFailure("WP7")
    }
}
