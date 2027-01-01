import Foundation

enum Flight3DLimit: Equatable, Sendable {
    case surface
    case msl(ft: Double)
    case agl(ft: Double)
    case unknownReference(ft: Double)                // live TFR whose AGL flag is nil: NOT assumed to be MSL
    case unlimited
    case missing
}

struct Flight3DVolumeInput: Equatable, Sendable {
    var id: String                                   // "as-<Airspace.id>" or "tfr-<notam>-<loop>"
    var cls: Flight3DAirspaceClass
    var name: String
    var limitsText: String                           // "<ceiling>/<floor>" in the 2D map's altitude text; bridge-made
    var rings: [[F3Coord]]                           // first ring outer, the rest holes
    var floor: Flight3DLimit
    var ceiling: Flight3DLimit
    var isLive: Bool                                 // from the FAA feed (false = bundled table)
    var isUpcoming: Bool                             // live TFR not yet in effect
}

struct Flight3DResolvedLimits: Equatable, Sendable {
    var floorM: Double
    var ceilingM: Double                             // = sceneTopM when openTop
    var hasFloorCap: Bool
    var hasCeilingCap: Bool
    var openTop: Bool                                // walls fade to alpha 0 at ceilingM, no top rim
    var questionable: Bool                           // a fallback was taken: label ends " ?"
}

struct Flight3DVolume: Equatable, Sendable {
    var id: String
    var cls: Flight3DAirspaceClass
    var label: String                                // "[UPCOMING ]<name> <limitsText>[ ?]"
    var isUpcoming: Bool
    var indexStart: Int                              // fill range in the airspace mesh; indexCount 0 = no fill
    var indexCount: Int
    var centroid: F3Vec3                             // for far-to-near ordering
    var labelAnchor: F3Vec3                          // rim vertex nearest the anchor, at the top rim (floor rim if open)
    var limits: Flight3DResolvedLimits
}

struct Flight3DRim: Equatable, Sendable {
    var volume: Int                                  // index into volumes
    var start: Int                                   // closed ring: rimPoints[start ..< start + count], last joins first
    var count: Int
}

struct Flight3DAirspaceResult: Sendable {
    var mesh: Flight3DMesh                           // walls wound outward-front, each cap triangle in BOTH windings
    var volumes: [Flight3DVolume]                    // at most maxVolumes
    var rimPoints: [F3Vec3]
    var rims: [Flight3DRim]
    var requested: Int                               // volumes offered
    var capsFailed: Int                              // volumes drawn walls-only because the area gate failed
    var ringsSkipped: Int                            // degenerate rings
    static let empty = Flight3DAirspaceResult(mesh: .empty, volumes: [], rimPoints: [], rims: [], requested: 0,
                                              capsFailed: 0, ringsSkipped: 0)
}

enum Flight3DAirspaceBuilder {
    /// Never returns nil and never drops a volume because a limit cannot be resolved: unknown reference, no
    /// terrain under the footprint, or ceiling <= floor all fall back to surface floor with an open top and
    /// questionable = true. AGL floors use the LOWEST terrain under the footprint, AGL ceilings the HIGHEST.
    static func resolve(floor: Flight3DLimit, ceiling: Flight3DLimit,
                        terrain: (lowestM: Double, highestM: Double)?, sceneFloorM: Double,
                        sceneTopM: Double) -> Flight3DResolvedLimits {
        preconditionFailure("WP6")
    }
    /// Volumes beyond maxVolumes or the vertex caps are dropped lowest safety rank first, then farthest first.
    static func build(volumes: [Flight3DVolumeInput], surface: Flight3DTerrainSurface, sceneTopM: Double,
                      palette: Flight3DPalette) -> Flight3DAirspaceResult {
        preconditionFailure("WP6")
    }
    /// Fills `order` with volume indices: non-safety classes far to near, then the safety group far to near.
    /// Insertion sort on at most maxVolumes entries; no allocation once `order` has capacity.
    static func drawOrder(_ volumes: [Flight3DVolume], eye: F3Vec3, into order: inout [Int]) {
        preconditionFailure("WP6")
    }
}
