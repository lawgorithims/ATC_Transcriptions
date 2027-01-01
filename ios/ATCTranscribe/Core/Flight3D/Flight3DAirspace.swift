import Foundation

// The airspace of one scene epoch: every volume's two limits turned into heights, its footprint stood up as
// walls and caps in one static mesh, and its outlines kept as points for the ribbons of each drawn frame.
//
// A volume drawn in the wrong place does not look wrong, so three rules decide every doubtful case:
//
//   1. Never dropped for a limit. A limit that cannot be turned into a height (no reference stated, no terrain
//      under the footprint to measure from, a ceiling at or under its own floor) does not remove the volume.
//      It is drawn from the surface up with an open top, and its label ends in a question mark.
//   2. Outer envelope. A limit above ground is one height for the whole footprint, while the ground under it
//      is not level. The floor is measured from the LOWEST ground under the footprint and the ceiling from the
//      HIGHEST, so the drawn volume holds every place the real one can be.
//   3. No cap on a guess. The flat fill of a floor or a ceiling is drawn only when its triangles add up to the
//      footprint's own area. Otherwise the volume keeps its walls and outlines and goes without.
//
// The picture is the scene's box and nothing above it. A volume whose floor is at or above the scene top has
// no part inside: it keeps its outline, drawn at the top of the box, and has no fill. Its limits are known, so
// it is NOT a doubtful case and carries no question mark.
//
// Only a count can drop a volume: the caps of `Flight3DLimits`. What is dropped is then the least restrictive
// and the farthest, and `requested` against `volumes.count` carries the number to the screen.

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

/// What the airspace builder hands the scene. `volumes` is in keep order: most restrictive class first, and
/// within a class the nearest first, which is also the order their labels are offered to the layout in.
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
    /// The bridge reads a figure of 99,999 ft or more as "unlimited", so no published limit is larger. A
    /// figure beyond it is not a limit anyone stated, and it is kept away from the vertex buffer.
    private static let maxFigureFt = 99_999.0
    private static let upcomingPrefix = "UPCOMING "
    private static let questionSuffix = " ?"
    /// A wall is the quad (aFloor, bFloor, bCeil, aCeil) of one ring edge a-b, cut along aFloor-bCeil.
    private static let quadIndices: [UInt32] = [0, 1, 2, 0, 2, 3]

    /// A volume's footprint in the local frame, ready to be ranked and stood up.
    private struct Footprint {
        let input: Int                               // index into the volumes offered
        let safetyRank: Int
        let outer: [F3Point2]                        // cleaned, counter-clockwise
        let holes: [[F3Point2]]                      // cleaned, clockwise
        let nearest: F3Point2                        // the outer-ring vertex nearest the scene origin
        let nearestM2: Double
    }

    /// One volume's geometry, held apart until it is known to fit the caps: a volume is drawn whole or not
    /// at all. `mesh.indices` number this piece's own vertices from 0.
    private struct Piece {
        var mesh = Flight3DMesh.empty
        var rimPoints: [F3Vec3] = []
        var rimCounts: [Int] = []                    // one closed rim each, in `rimPoints` order
        var capsFailed = false
    }

    // MARK: Limits

    /// Never returns nil and never drops a volume because a limit cannot be resolved: unknown reference, no
    /// terrain under the footprint, or ceiling <= floor all fall back to surface floor with an open top and
    /// questionable = true. AGL floors use the LOWEST terrain under the footprint, AGL ceilings the HIGHEST.
    ///
    /// "Surface" is `sceneFloorM`, which lies under all the terrain of the scene: the walls then reach the
    /// ground wherever the ground is, and the depth test trims them to it. A ceiling at or above `sceneTopM`
    /// is an open top there, which by itself is no doubt about the limit.
    ///
    /// "ceiling <= floor" is said of the two limits as published, before the scene top cuts anything. A floor
    /// at or above `sceneTopM` under a higher ceiling is a sound volume that the scene does not reach: floor
    /// and ceiling both come back as `sceneTopM`, with the doubt its limits carry and no more. `build` draws
    /// that as an outline at the top of the scene and no fill.
    ///
    /// ⚠️ Do not send that case to the fallback. The bundled table holds restricted and warning areas that
    /// begin at FL180 and above; from the surface up, each would stand as a wall at the aircraft's own height
    /// where no such airspace is.
    ///
    /// ⚠️ An unknown-reference ceiling takes the HIGHER of its two readings (above sea level, above the highest
    /// ground), never the figure as a sea-level altitude alone: over high ground that reading puts the ceiling
    /// under the surface and the volume disappears.
    ///
    /// A figure that is not a number, or beyond any published limit, is asserted and read as `missing`. A
    /// scene whose floor is not below its top is asserted and replaced by a box of the least scene height.
    static func resolve(floor: Flight3DLimit, ceiling: Flight3DLimit,
                        terrain: (lowestM: Double, highestM: Double)?, sceneFloorM: Double,
                        sceneTopM: Double) -> Flight3DResolvedLimits {
        let sceneIsABox = sceneFloorM.isFinite && sceneTopM.isFinite && sceneFloorM < sceneTopM
        assert(sceneIsABox, "the scene's floor is a height below its top")
        let baseM = sceneFloorM.isFinite ? sceneFloorM : 0
        let topM = sceneIsABox ? sceneTopM : baseM + Flight3DLimits.sceneTopFloorFt * Flight3DGeo.metersPerFoot
        let fallback = Flight3DResolvedLimits(floorM: baseM, ceilingM: topM, hasFloorCap: false, hasCeilingCap: false,
                                              openTop: true, questionable: true)
        let ground = usableExtremes(terrain)
        guard let low = floorEdge(floor, terrain: ground, sceneFloorM: baseM),
              let high = ceilingEdge(ceiling, terrain: ground) else { return fallback }
        if let ceilingM = high.heightM, ceilingM <= low.heightM { return fallback }

        var limits = Flight3DResolvedLimits(floorM: min(low.heightM, topM), ceilingM: topM, hasFloorCap: low.hasCap,
                                            hasCeilingCap: false, openTop: true,
                                            questionable: low.questionable || high.questionable)
        if let ceilingM = high.heightM, ceilingM < topM {
            limits.ceilingM = ceilingM
            limits.hasCeilingCap = true
            limits.openTop = false
        }
        assert(limits.floorM.isFinite && limits.floorM <= limits.ceilingM && limits.ceilingM <= topM,
               "a resolved volume is a finite slab inside the scene, of no height when it begins at the scene top")
        assert(limits.openTop != limits.hasCeilingCap, "a top is either capped or open, never both and never neither")
        return limits
    }

    /// The floor's height, whether it is a real floor (and gets a cap and a rim) and whether it is in doubt.
    /// nil: the limit is measured from the ground and there is no ground to measure from, so the whole volume
    /// takes the fallback.
    private static func floorEdge(_ limit: Flight3DLimit, terrain: (lowestM: Double, highestM: Double)?,
                                  sceneFloorM: Double) -> (heightM: Double, hasCap: Bool, questionable: Bool)? {
        assert(sceneFloorM.isFinite, "the surface is a height")
        let fromTheSurfaceInDoubt = (heightM: sceneFloorM, hasCap: false, questionable: true)
        switch limit {
        case .surface:
            return (sceneFloorM, false, false)
        case .msl(let ft):
            guard let aboveSeaM = metres(ft: ft) else { return fromTheSurfaceInDoubt }
            return (aboveSeaM, true, false)
        case .agl(let ft):
            guard let aboveGroundM = metres(ft: ft) else { return fromTheSurfaceInDoubt }
            guard let terrain else { return nil }
            return (terrain.lowestM + aboveGroundM, true, false)
        case .unknownReference, .unlimited, .missing:
            return fromTheSurfaceInDoubt
        }
    }

    /// The ceiling's height (nil: open top) and whether it is in doubt. nil as a whole: take the fallback.
    /// A ceiling "at the surface" encloses nothing and is one of those.
    private static func ceilingEdge(_ limit: Flight3DLimit, terrain: (lowestM: Double, highestM: Double)?)
        -> (heightM: Double?, questionable: Bool)? {
        let openInDoubt: (heightM: Double?, questionable: Bool) = (nil, true)
        switch limit {
        case .msl(let ft):
            guard let aboveSeaM = metres(ft: ft) else { return openInDoubt }
            return (aboveSeaM, false)
        case .agl(let ft):
            guard let aboveGroundM = metres(ft: ft) else { return openInDoubt }
            guard let terrain else { return nil }
            return (terrain.highestM + aboveGroundM, false)
        case .unknownReference(let ft):
            guard let figureM = metres(ft: ft) else { return openInDoubt }
            guard let terrain else { return nil }
            return (max(figureM, terrain.highestM + figureM), true)
        case .unlimited:
            return (nil, false)
        case .missing:
            return openInDoubt
        case .surface:
            return nil
        }
    }

    private static func metres(ft: Double) -> Double? {
        let published = abs(ft) <= maxFigureFt        // written so that a NaN fails the comparison
        assert(published, "a limit's figure is a number of feet below the unlimited mark")
        return published ? ft * Flight3DGeo.metersPerFoot : nil
    }

    private static func usableExtremes(_ terrain: (lowestM: Double, highestM: Double)?)
        -> (lowestM: Double, highestM: Double)? {
        guard let terrain else { return nil }
        let ordered = terrain.lowestM.isFinite && terrain.highestM.isFinite && terrain.lowestM <= terrain.highestM
        assert(ordered, "terrain extremes are two heights, the lowest first")
        return ordered ? terrain : nil
    }

    // MARK: Build

    /// Volumes beyond maxVolumes or the vertex caps are dropped lowest safety rank first, then farthest first.
    ///
    /// The volumes are ranked (most restrictive class first, then by how near the outer ring comes to the
    /// scene origin) and taken in that order until one does not fit `maxVolumes`, the airspace vertex and
    /// index caps or `maxRimPoints`. That one and every volume after it are left out, so whatever is missing
    /// is always less restrictive or farther than everything shown. `volumes` comes back in the same order.
    ///
    /// A ring is skipped and counted in `ringsSkipped` when it has more than `maxRingVertices` points as
    /// given, a point that is not a number (asserted), fewer than three points once cleaned, or less area
    /// than `minRingAreaM2`. A volume whose first ring is skipped has no shape and is not drawn; that is the
    /// only way a volume is lost other than to a cap, and it still counts in `requested`.
    ///
    /// Fills: walls for every class that is not outline-only, front faces outward, so that culling the front
    /// leaves the far walls; caps only where `triangulate` answers; nothing for a volume that begins at the
    /// scene top, which has no height inside the scene. Rims: for every class, see `appendRims`.
    static func build(volumes: [Flight3DVolumeInput], surface: Flight3DTerrainSurface, sceneTopM: Double,
                      palette: Flight3DPalette) -> Flight3DAirspaceResult {
        assert(surface.lowestM.isFinite, "a surface reports a lowest height, 0 when it has no data")
        let lowestM = surface.lowestM.isFinite ? surface.lowestM : 0
        var result = Flight3DAirspaceResult.empty
        result.requested = volumes.count
        var footprints: [Footprint] = []
        footprints.reserveCapacity(volumes.count)
        for index in volumes.indices {
            guard let footprint = makeFootprint(of: volumes[index], input: index, frame: surface.frame,
                                                ringsSkipped: &result.ringsSkipped) else { continue }
            footprints.append(footprint)
        }
        // The input index settles every tie, so the order does not rest on the sort being stable.
        footprints.sort { ($0.safetyRank, $0.nearestM2, $0.input) < ($1.safetyRank, $1.nearestM2, $1.input) }

        for footprint in footprints {
            guard result.volumes.count < Flight3DLimits.maxVolumes else { break }
            let volume = volumes[footprint.input]
            let limits = resolve(floor: volume.floor, ceiling: volume.ceiling,
                                 terrain: surface.extremesM(ring: footprint.outer),
                                 sceneFloorM: lowestM - Flight3DLimits.surfaceFloorBelowLowestM, sceneTopM: sceneTopM)
            var piece = Piece()
            if !volume.cls.isOutlineOnly && limits.floorM < limits.ceilingM {
                appendFill(of: volume, footprint: footprint, limits: limits, color: palette.airspace(volume.cls), to: &piece)
            }
            appendRims(of: footprint, limits: limits, surface: surface, lowestM: lowestM, to: &piece)
            guard keep(piece, of: volume, footprint: footprint, limits: limits, surface: surface, lowestM: lowestM,
                       in: &result) else { break }
        }
        assert(result.volumes.count <= Flight3DLimits.maxVolumes && result.rimPoints.count <= Flight3DLimits.maxRimPoints,
               "the kept volumes and their rims fit the caps")
        assert(result.mesh.vertexCount <= Flight3DLimits.maxAirspaceVertices
               && result.mesh.indices.count <= Flight3DLimits.maxAirspaceIndices, "the fills fit the buffers sized from the caps")
        return result
    }

    /// The volume's rings in the local frame, cleaned and wound (outer counter-clockwise, holes clockwise).
    /// nil when the first ring cannot be drawn: the volume then has no shape. Every ring left out is counted.
    private static func makeFootprint(of volume: Flight3DVolumeInput, input: Int, frame: Flight3DLocalFrame,
                                      ringsSkipped: inout Int) -> Footprint? {
        guard let first = volume.rings.first, let outerRing = localRing(first, frame: frame) else {
            ringsSkipped += 1
            return nil
        }
        let outer = Flight3DPolygon.signedAreaM2(outerRing) < 0 ? Array(outerRing.reversed()) : outerRing
        var holes: [[F3Point2]] = []
        for ring in volume.rings.dropFirst() {
            guard let hole = localRing(ring, frame: frame) else {
                ringsSkipped += 1
                continue
            }
            holes.append(Flight3DPolygon.signedAreaM2(hole) > 0 ? Array(hole.reversed()) : hole)
        }
        var nearest = outer[0], nearestM2 = Double.infinity
        for point in outer where point.x * point.x + point.y * point.y < nearestM2 {
            nearest = point
            nearestM2 = point.x * point.x + point.y * point.y
        }
        assert(outer.count >= 3 && Flight3DPolygon.signedAreaM2(outer) > 0, "the outer ring is counter-clockwise")
        assert(nearestM2.isFinite, "a ring of finite points has a nearest one")
        return Footprint(input: input, safetyRank: volume.cls.safetyRank, outer: outer, holes: holes,
                         nearest: nearest, nearestM2: nearestM2)
    }

    /// One ring in local metres, cleaned. nil for a ring that is not drawn (the list is in `build`'s comment).
    ///
    /// The point cap is applied to the ring AS GIVEN, before any work is done on it: it is what bounds every
    /// loop over a ring in this file and in the terrain query, whatever a feed sends.
    private static func localRing(_ ring: [F3Coord], frame: Flight3DLocalFrame) -> [F3Point2]? {
        guard ring.count >= 3, ring.count <= Flight3DLimits.maxRingVertices else { return nil }
        let finite = ring.allSatisfy { $0.latDeg.isFinite && $0.lonDeg.isFinite }
        assert(finite, "a non-finite coordinate must not reach the core")
        guard finite else { return nil }
        var local: [F3Point2] = []
        local.reserveCapacity(ring.count)
        for coordinate in ring {
            let world = frame.world(coordinate, altitudeM: 0)
            local.append(F3Point2(x: world.x, y: world.y))
        }
        guard let cleaned = Flight3DPolygon.cleaned(local),
              abs(Flight3DPolygon.signedAreaM2(cleaned)) >= Flight3DLimits.minRingAreaM2 else { return nil }
        assert(cleaned.count >= 3 && cleaned.count <= Flight3DLimits.maxRingVertices, "cleaning only ever drops points")
        return cleaned
    }

    /// Adds `piece` to the result as the next volume, or answers false and changes nothing when it would pass
    /// a cap. Indices are moved from the piece's own numbering to the mesh's.
    private static func keep(_ piece: Piece, of volume: Flight3DVolumeInput, footprint: Footprint,
                             limits: Flight3DResolvedLimits, surface: Flight3DTerrainSurface, lowestM: Double,
                             in result: inout Flight3DAirspaceResult) -> Bool {
        let fits = result.mesh.vertexCount + piece.mesh.vertexCount <= Flight3DLimits.maxAirspaceVertices
            && result.mesh.indices.count + piece.mesh.indices.count <= Flight3DLimits.maxAirspaceIndices
            && result.rimPoints.count + piece.rimPoints.count <= Flight3DLimits.maxRimPoints
        guard fits else { return false }
        assert(!piece.rimCounts.isEmpty, "every volume has at least one rim")
        assert(piece.mesh.indices.allSatisfy { Int($0) < piece.mesh.vertexCount }, "a piece indexes its own vertices")

        let firstVertex = UInt32(result.mesh.vertexCount), firstIndex = result.mesh.indices.count
        result.mesh.vertices.append(contentsOf: piece.mesh.vertices)
        for index in piece.mesh.indices { result.mesh.indices.append(firstVertex + index) }
        var start = result.rimPoints.count
        for count in piece.rimCounts {
            result.rims.append(Flight3DRim(volume: result.volumes.count, start: start, count: count))
            start += count
        }
        result.rimPoints.append(contentsOf: piece.rimPoints)
        if piece.capsFailed { result.capsFailed += 1 }

        // The label sits on the outline the eye finds first: the top rim, or the lower one under an open top.
        let anchorM = limits.openTop
            ? lowerRimHeightM(at: footprint.nearest, limits: limits, surface: surface, lowestM: lowestM) : limits.ceilingM
        let centre = centroid(of: footprint.outer)
        result.volumes.append(Flight3DVolume(
            id: volume.id, cls: volume.cls, label: label(of: volume, questionable: limits.questionable),
            isUpcoming: volume.isUpcoming, indexStart: firstIndex, indexCount: piece.mesh.indices.count,
            centroid: F3Vec3(x: centre.x, y: centre.y, z: (limits.floorM + limits.ceilingM) / 2),
            labelAnchor: F3Vec3(x: footprint.nearest.x, y: footprint.nearest.y, z: anchorM), limits: limits))
        return true
    }

    private static func label(of volume: Flight3DVolumeInput, questionable: Bool) -> String {
        var text = volume.isUpcoming ? upcomingPrefix : ""
        text += volume.name
        if !volume.name.isEmpty && !volume.limitsText.isEmpty { text += " " }
        text += volume.limitsText
        if questionable { text += questionSuffix }
        return text
    }

    // MARK: Fill

    /// Walls round every ring, and the caps when the footprint can be filled exactly.
    ///
    /// The wall alpha is the same at the bottom and the top, except under an open top, where it runs out to 0
    /// at the scene top: the volume has no upper edge there, and a hard one would draw a ceiling nobody
    /// published. An upcoming volume is fainter throughout.
    private static func appendFill(of volume: Flight3DVolumeInput, footprint: Footprint, limits: Flight3DResolvedLimits,
                                   color: Flight3DColor, to piece: inout Piece) {
        let scale = volume.isUpcoming ? Flight3DLimits.upcomingAlphaScale : 1
        let wallAlpha = (volume.cls.isSafetyGroup ? Flight3DLimits.wallAlphaSafety : Flight3DLimits.wallAlpha) * scale
        assert(!volume.cls.isOutlineOnly, "an outline-only class is never filled")
        assert(wallAlpha > 0 && wallAlpha < 1, "a wall is a tint: the ground shows through it")
        let bottom = color.withAlpha(wallAlpha), top = color.withAlpha(limits.openTop ? 0 : wallAlpha)
        appendWalls(round: footprint.outer, limits: limits, bottom: bottom, top: top, to: &piece.mesh)
        for hole in footprint.holes {
            appendWalls(round: hole, limits: limits, bottom: bottom, top: top, to: &piece.mesh)
        }
        guard limits.hasFloorCap || limits.hasCeilingCap else { return }
        guard let fill = capFill(of: footprint) else {
            piece.capsFailed = true
            return
        }
        if limits.hasFloorCap {
            appendCap(fill.polygon, triangles: fill.triangles, heightM: limits.floorM,
                      color: color.withAlpha(Flight3DLimits.floorCapAlpha * scale), to: &piece.mesh)
        }
        if limits.hasCeilingCap {
            appendCap(fill.polygon, triangles: fill.triangles, heightM: limits.ceilingM,
                      color: color.withAlpha(Flight3DLimits.ceilingCapAlpha * scale), to: &piece.mesh)
        }
    }

    /// One quad per edge of `ring`.
    ///
    /// ⚠️ The winding is the picture. With the outer ring counter-clockwise and a hole clockwise, the quad
    /// (aFloor, bFloor, bCeil, aCeil) is counter-clockwise seen from OUTSIDE the volume, so its front faces
    /// out. The batch culls front faces: what is left is the far side of the volume, one thin layer of colour
    /// over the ground instead of two. Reverse a ring here and the near walls are drawn instead.
    private static func appendWalls(round ring: [F3Point2], limits: Flight3DResolvedLimits, bottom: Flight3DColor,
                                    top: Flight3DColor, to mesh: inout Flight3DMesh) {
        assert(ring.count >= 3 && ring.count <= Flight3DLimits.maxRingVertices, "a cleaned ring within the point cap")
        assert(limits.floorM < limits.ceilingM, "a wall has a height")
        guard limits.floorM < limits.ceilingM, var a = ring.last else { return }
        for b in ring {
            let base = UInt32(mesh.vertexCount)
            appendVertex(a, heightM: limits.floorM, color: bottom, to: &mesh)
            appendVertex(b, heightM: limits.floorM, color: bottom, to: &mesh)
            appendVertex(b, heightM: limits.ceilingM, color: top, to: &mesh)
            appendVertex(a, heightM: limits.ceilingM, color: top, to: &mesh)
            for offset in quadIndices { mesh.indices.append(base + offset) }
            a = b
        }
    }

    /// The footprint as one polygon (holes bridged in) and its triangles, or nil when no exact fill is to be
    /// had: a hole that cannot be bridged, triangles that miss the footprint's area, or a polygon past the
    /// point cap, which bounds the ear clipping. The expected area is the shoelace of the rings themselves, so
    /// it does not depend on anything the triangulation did.
    private static func capFill(of footprint: Footprint) -> (polygon: [F3Point2], triangles: [Int])? {
        var expectedM2 = abs(Flight3DPolygon.signedAreaM2(footprint.outer))
        var points = footprint.outer.count
        for hole in footprint.holes {
            expectedM2 -= abs(Flight3DPolygon.signedAreaM2(hole))
            points += hole.count + 2                 // the hole and the two ends of its bridge once more
        }
        guard points <= Flight3DLimits.maxRingVertices,
              let polygon = Flight3DPolygon.merged(outer: footprint.outer, holes: footprint.holes),
              let triangles = Flight3DPolygon.triangulate(polygon, expectedAreaM2: expectedM2) else { return nil }
        assert(polygon.count == points, "bridging adds each hole and its bridge ends, nothing else")
        assert(triangles.count % 3 == 0 && triangles.allSatisfy { $0 >= 0 && $0 < polygon.count },
               "whole triangles over the polygon's own vertices")
        return (polygon, triangles)
    }

    /// A flat fill at one height.
    ///
    /// ⚠️ Every triangle is written twice, once in each winding. The batch culls front faces and the eye can be
    /// above or below a cap; with both windings exactly one copy survives from either side. Written once, a
    /// ceiling would vanish from below or a floor from above.
    private static func appendCap(_ polygon: [F3Point2], triangles: [Int], heightM: Double, color: Flight3DColor,
                                  to mesh: inout Flight3DMesh) {
        assert(triangles.count % 3 == 0, "whole triangles")
        assert(triangles.allSatisfy { $0 >= 0 && $0 < polygon.count }, "every index names a polygon vertex")
        let base = UInt32(mesh.vertexCount)
        for point in polygon { appendVertex(point, heightM: heightM, color: color, to: &mesh) }
        for k in stride(from: 0, to: triangles.count - 2, by: 3) {
            let i = base + UInt32(triangles[k]), j = base + UInt32(triangles[k + 1]), l = base + UInt32(triangles[k + 2])
            mesh.indices.append(i); mesh.indices.append(j); mesh.indices.append(l)
            mesh.indices.append(i); mesh.indices.append(l); mesh.indices.append(j)
        }
    }

    /// Positions are narrowed to Float here and nowhere earlier. `aux` is 0: it is the terrain's own field.
    private static func appendVertex(_ point: F3Point2, heightM: Double, color: Flight3DColor, to mesh: inout Flight3DMesh) {
        assert(point.x.isFinite && point.y.isFinite && heightM.isFinite, "a vertex is a finite point")
        mesh.vertices.append(Float(point.x))
        mesh.vertices.append(Float(point.y))
        mesh.vertices.append(Float(heightM))
        mesh.vertices.append(color.r)
        mesh.vertices.append(color.g)
        mesh.vertices.append(color.b)
        mesh.vertices.append(color.a)
        mesh.vertices.append(0)
    }

    // MARK: Rims

    /// The outlines of one volume, a closed ring of points each: for every ring of the footprint, the top rim
    /// at the ceiling unless the top is open, then the lower rim (see `lowerRimHeightM`).
    ///
    /// So every volume has at least one rim, whatever its limits resolved to and whether or not it has a
    /// fill: the rim is what says "an airspace boundary is here" when the faint fill is off, unseen or absent.
    private static func appendRims(of footprint: Footprint, limits: Flight3DResolvedLimits,
                                   surface: Flight3DTerrainSurface, lowestM: Double, to piece: inout Piece) {
        assert(piece.rimCounts.isEmpty, "a volume's rims are written once")
        for ringIndex in 0 ... footprint.holes.count {
            let ring = ringIndex == 0 ? footprint.outer : footprint.holes[ringIndex - 1]
            if !limits.openTop {
                for point in ring { piece.rimPoints.append(F3Vec3(x: point.x, y: point.y, z: limits.ceilingM)) }
                piece.rimCounts.append(ring.count)
            }
            for point in ring {
                let heightM = lowerRimHeightM(at: point, limits: limits, surface: surface, lowestM: lowestM)
                piece.rimPoints.append(F3Vec3(x: point.x, y: point.y, z: heightM))
            }
            piece.rimCounts.append(ring.count)
        }
        assert(piece.rimCounts.count >= footprint.holes.count + 1, "at least one rim round every ring")
    }

    /// The height of the lower rim at one ring point: the floor, or the drawn surface under the point where
    /// that is higher (the scene's lowest height where the surface has none), lifted by `rimLiftMinM` so that
    /// the depth buffer does not bury it. A volume with no real floor has its lower rim on the surface all round.
    ///
    /// ⚠️ The floor alone is not enough. A floor stated above ground is drawn from the LOWEST ground under the
    /// footprint, so over rough country most of that level lies inside the hills, and a volume with an open
    /// top has no upper rim to be seen by instead: real restricted areas and MOAs of the bundled table were
    /// left without one rim point above the surface. No airspace lies under the ground, so where the floor
    /// is below the surface, the surface is the volume's true lower edge.
    private static func lowerRimHeightM(at point: F3Point2, limits: Flight3DResolvedLimits,
                                        surface: Flight3DTerrainSurface, lowestM: Double) -> Double {
        let groundM = surface.heightM(x: point.x, y: point.y) ?? lowestM
        assert(groundM.isFinite, "the drawn surface answers a height or nothing")
        let onTheGroundM = groundM + Flight3DLimits.rimLiftMinM
        return limits.hasFloorCap ? max(limits.floorM, onTheGroundM) : onTheGroundM
    }

    /// The area centroid of a ring, kept inside the ring's bounding box. It orders the volumes far to near
    /// and nothing else, so a ring that crosses itself (whose centroid can land anywhere) only needs an
    /// answer that is near the ring.
    private static func centroid(of ring: [F3Point2]) -> F3Point2 {
        assert(ring.count >= 3, "a footprint ring")
        guard let origin = ring.first else { return F3Point2(x: 0, y: 0) }
        var twiceAreaM2 = 0.0, momentX = 0.0, momentY = 0.0
        var minX = 0.0, maxX = 0.0, minY = 0.0, maxY = 0.0
        var previous = F3Point2(x: 0, y: 0)
        // Taken about the first point, as the shoelace area is, so a far ring does not lose its shape in rounding.
        for vertex in ring.dropFirst() {
            let current = F3Point2(x: vertex.x - origin.x, y: vertex.y - origin.y)
            let cross = previous.x * current.y - current.x * previous.y
            twiceAreaM2 += cross
            momentX += (previous.x + current.x) * cross
            momentY += (previous.y + current.y) * cross
            minX = min(minX, current.x); maxX = max(maxX, current.x)
            minY = min(minY, current.y); maxY = max(maxY, current.y)
            previous = current
        }
        guard twiceAreaM2 != 0 else { return origin }
        let out = F3Point2(x: origin.x + min(max(momentX / (3 * twiceAreaM2), minX), maxX),
                           y: origin.y + min(max(momentY / (3 * twiceAreaM2), minY), maxY))
        assert(out.x.isFinite && out.y.isFinite, "the centroid of finite points is a point")
        return out
    }

    // MARK: Draw order

    /// Fills `order` with volume indices: non-safety classes far to near, then the safety group far to near.
    /// Insertion sort on at most maxVolumes entries; no allocation once `order` has capacity.
    ///
    /// "Far" is the horizontal distance from the eye to the volume's centroid. Far to near, because the fills
    /// are blended and a nearer one must go over a farther one; the safety group last, so that whatever else
    /// is tinted, a restricted or prohibited area or a TFR is the top layer of colour. Every volume is listed,
    /// with or without a fill; equal keys keep their order in `volumes`, so the answer is the same every frame.
    ///
    /// More volumes than `maxVolumes` are asserted and the extra ones left out. An eye that is not a number
    /// is asserted and read as the scene origin.
    static func drawOrder(_ volumes: [Flight3DVolume], eye: F3Vec3, into order: inout [Int]) {
        assert(volumes.count <= Flight3DLimits.maxVolumes, "the builder keeps at most maxVolumes")
        let finite = eye.x.isFinite && eye.y.isFinite
        assert(finite, "a non-finite eye must not reach the core")
        let eyeX = finite ? eye.x : 0, eyeY = finite ? eye.y : 0
        let count = min(volumes.count, Flight3DLimits.maxVolumes)
        order.removeAll(keepingCapacity: true)
        for index in 0 ..< count {
            let isSafety = volumes[index].cls.isSafetyGroup
            let distanceM2 = horizontalM2(volumes[index].centroid, eyeX, eyeY)
            order.append(index)
            var slot = order.count - 1
            // Each turn moves one earlier entry a place later, so the entries already placed bound the loop.
            for _ in 0 ..< index {
                let before = volumes[order[slot - 1]]
                let staysBefore = before.cls.isSafetyGroup != isSafety
                    ? !before.cls.isSafetyGroup : horizontalM2(before.centroid, eyeX, eyeY) >= distanceM2
                if staysBefore { break }
                order[slot] = order[slot - 1]
                slot -= 1
            }
            order[slot] = index
        }
        assert(order.count == count, "every volume is listed once")
    }

    private static func horizontalM2(_ point: F3Vec3, _ eyeX: Double, _ eyeY: Double) -> Double {
        (point.x - eyeX) * (point.x - eyeX) + (point.y - eyeY) * (point.y - eyeY)
    }
}
