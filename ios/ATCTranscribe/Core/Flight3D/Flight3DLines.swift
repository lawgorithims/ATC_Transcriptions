import Foundation

// Every line in the picture is made here, on the CPU, as triangles that are already projected: rims, stalks,
// poles, rings, the route. Metal has no wide lines, and a width decided in a shader could not be checked
// without a GPU. So the shader draws these vertices as they are (uniform block 1 is the identity), and the
// near-plane clip, the width in pixels, the soft edge, the dashes and the distance fade are all decided in
// this file, where a test can read every number.

/// The distance fade of the shaders, evaluated on the CPU for lines.
///
/// ⚠️ This is the `.metal` file's `flight3dHaze` and `flight3dRing` written a second time. A line that fades
/// by a different law than the terrain under it would stand out against the haze at the edge of the scene,
/// so a change to either copy is a change to both; `testFadeMatchesShaderFormula` holds this one to the text
/// of the shader.
struct Flight3DFade: Equatable, Sendable {
    var centreX: Double                              // ownship, world metres
    var centreY: Double
    var hazeDistanceM: Double
    var hazeMax: Double
    var ringStartM: Double
    var ringEndM: Double

    /// The shader divides by `max(hazeDistanceM, 1)`, so that a block that was never filled cannot divide by 0.
    private static let minHazeDistanceM = 1.0

    /// The shader's fade: max(min(1 - exp(-(d/D)^2), hazeMax), smoothstep(ringStart, ringEnd, d)).
    /// 1 (faded out) for a point that is not a number.
    func amount(x: Double, y: Double) -> Double {
        let f = terms(x: x, y: y)
        return max(f.haze, f.ring)
    }

    /// The ring term alone (what multiplies alpha). 1 (faded out) for a point that is not a number.
    func ringAmount(x: Double, y: Double) -> Double {
        terms(x: x, y: y).ring
    }

    /// Both terms from one distance, because the ribbon writer needs both at every end of every line.
    ///
    /// A point that is not a number has no distance; it is treated as infinitely far (both terms 1), so it
    /// fades out instead of carrying a NaN into a vertex colour. A ring that ends nearer than it starts is
    /// asserted and fades as a hard step at its end.
    fileprivate func terms(x: Double, y: Double) -> (haze: Double, ring: Double) {
        assert(!(ringEndM < ringStartM), "the ring fade ends no nearer than it starts")
        let dx = x - centreX, dy = y - centreY
        let d = (dx * dx + dy * dy).squareRoot()
        guard d.isFinite else { return (1, 1) }
        let q = d / max(hazeDistanceM, Self.minHazeDistanceM)
        let haze = min(1 - exp(-q * q), hazeMax)
        let ring = Self.smoothstep(ringStartM, ringEndM, d)
        assert(ring >= 0 && ring <= 1, "the ring term is a share of alpha")
        return (haze.isFinite ? haze : 1, ring)
    }

    /// Metal's smoothstep. It is undefined there when the edges are not in order; here that case is a hard
    /// step at `hi`, so a fade whose ring has no width still ends the picture at the ring.
    private static func smoothstep(_ lo: Double, _ hi: Double, _ v: Double) -> Double {
        guard hi > lo else { return v >= hi ? 1 : 0 }
        let t = min(max((v - lo) / (hi - lo), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// Expands world-space segments into screen-space ribbons, already projected (NDC, w = 1), with a one-pixel
/// feather each side whose outer alpha is 0. Segments are clipped to the near plane in clip space first.
/// One writer per frame shares one budget of Flight3DLimits.maxRibbonSegments across all calls.
///
/// A ribbon is eight vertices, four across each end of the segment (outer feather, core edge, core edge,
/// outer feather), joined by three quads. Its width is set in drawable pixels AFTER the divide by w, which
/// is why a stalk 40 NM away is as wide as one beside the aircraft. Depth is the segment's own: NDC z is
/// linear along a projected straight line, so the two end values interpolate exactly.
///
/// ⚠️ The clip comes BEFORE the divide. A segment with one end behind the eye has a negative w there; divided
/// as it is, that end lands mirrored on the far side of the screen and the line is drawn through the whole
/// picture. Nothing downstream can repair it: these vertices reach the GPU with w = 1.
///
/// ⚠️ The budget is first come, first served. Callers add lines highest priority first, so that what is
/// dropped at the cap is the lowest; `dropped` reaches the screen as "N lines not drawn".
struct Flight3DRibbonWriter: Sendable {
    /// Four vertices across each end; three quads of two triangles between the ends.
    private static let verticesPerSegment = 8
    private static let indicesPerSegment = 18
    private static let vertexFloatsPerSegment = verticesPerSegment * Flight3DLimits.vertexFloats
    /// At or behind the eye a point has no place on screen; this keeps the divide away from zero for a
    /// matrix whose near plane does not already do so.
    private static let minClipW = 1.0e-4
    /// Segments are cut to this many half-screens from the centre. A line that leaves the near plane far to
    /// one side would otherwise get an end millions of NDC units away, where a Float steps by whole pixels
    /// and the part of the line that IS on screen shivers.
    private static let guardBandNdc = 4.0
    /// Shorter than this on screen a segment has no direction to be wide across.
    private static let minLengthPx = 0.01
    /// Loop bound of one dashed call.
    private static let maxDashesPerCall = 64

    private let viewProjection: F3Mat4
    private let fade: Flight3DFade
    private let hazeColor: Flight3DColor
    private let halfWidthPx: Double
    private let halfHeightPx: Double
    private let pxPerPt: Double
    private(set) var written: Int
    private(set) var dropped: Int

    /// One end of the visible part of a segment: its place in NDC and where along a-b it is (0 at a, 1 at b).
    private struct End {
        var x: Double
        var y: Double
        var z: Double
        var t: Double
    }

    /// The part of a segment still inside, as a parameter range along a-b, narrowed one plane at a time.
    private struct Span {
        var t0 = 0.0
        var t1 = 1.0

        /// `fa` and `fb` are the two ends' signed distances from one plane, positive inside. False when
        /// nothing of the segment is left.
        mutating func keep(_ fa: Double, _ fb: Double) -> Bool {
            if fa < 0 && fb < 0 { return false }
            if fa < 0 {
                t0 = max(t0, fa / (fa - fb))
            } else if fb < 0 {
                t1 = min(t1, fa / (fa - fb))
            }
            return t0 <= t1
        }
    }

    /// A scale that is not a positive number is asserted and taken as 1 pixel per point.
    init(viewProjection: F3Mat4, viewport: Flight3DViewport, fade: Flight3DFade, hazeColor: Flight3DColor) {
        let scaleOK = viewport.scale.isFinite && viewport.scale > 0
        assert(scaleOK, "a viewport has a positive number of pixels per point")
        self.viewProjection = viewProjection
        self.fade = fade
        self.hazeColor = hazeColor
        halfWidthPx = Double(viewport.widthPx) / 2
        halfHeightPx = Double(viewport.heightPx) / 2
        pxPerPt = scaleOK ? viewport.scale : 1
        written = 0
        dropped = 0
        assert(halfWidthPx >= 0.5 && halfHeightPx >= 0.5, "a drawable is at least one pixel each way")
    }

    /// Appends 8 vertices and 18 indices, or nothing when the segment is clipped away (returns true) or the
    /// budget or the dynamic caps are spent (returns false and counts it in `dropped`).
    ///
    /// `written + dropped` counts every call that had something to draw. A segment with nothing to draw is
    /// not counted and returns true: one wholly outside the view volume, one shorter than a hundredth of a
    /// pixel on screen, and (asserted) one with an end that is not a number or a width that is not positive.
    /// A vertex array that does not hold whole vertices is asserted and treated as full.
    /// With `applyFade` each end is tinted toward the haze colour and thinned by the ring fade at its own
    /// world position, as the terrain under it is.
    mutating func append(_ a: F3Vec3, _ b: F3Vec3, widthPt: Double, color: Flight3DColor, applyFade: Bool,
                         vertices: inout [Float], indices: inout [UInt32]) -> Bool {
        let valid = Self.isFinite(a) && Self.isFinite(b) && widthPt.isFinite && widthPt > 0
        assert(valid, "a line has two finite ends and a positive width")
        guard valid, let ends = visibleEnds(a, b) else { return true }
        let dxPx = (ends.to.x - ends.from.x) * halfWidthPx, dyPx = (ends.to.y - ends.from.y) * halfHeightPx
        let lengthPx = (dxPx * dxPx + dyPx * dyPx).squareRoot()
        guard lengthPx >= Self.minLengthPx else { return true }

        let aligned = vertices.count % Flight3DLimits.vertexFloats == 0
        assert(aligned, "the vertex array holds whole vertices")
        let fits = aligned && written < Flight3DLimits.maxRibbonSegments
            && vertices.count + Self.vertexFloatsPerSegment <= Flight3DLimits.maxDynamicVertices * Flight3DLimits.vertexFloats
            && indices.count + Self.indicesPerSegment <= Flight3DLimits.maxDynamicIndices
        guard fits else {
            dropped += 1
            return false
        }

        // Unit normal in pixels (y up), to the left of a -> b, then back to NDC one axis at a time: a pixel
        // is not the same size in NDC across and up unless the view is square.
        let corePx = widthPt * pxPerPt / 2, outerPx = corePx + Flight3DLimits.featherPx
        let nx = -dyPx / lengthPx / halfWidthPx, ny = dxPx / lengthPx / halfHeightPx
        let along = b - a
        let base = UInt32(vertices.count / Flight3DLimits.vertexFloats)
        let sizeBefore = vertices.count
        let tintFrom = applyFade ? faded(color, at: a + along.scaled(ends.from.t)) : color
        let tintTo = applyFade ? faded(color, at: a + along.scaled(ends.to.t)) : color
        Self.putEnd(&vertices, ends.from, nx: nx, ny: ny, corePx: corePx, outerPx: outerPx, tintFrom)
        Self.putEnd(&vertices, ends.to, nx: nx, ny: ny, corePx: corePx, outerPx: outerPx, tintTo)
        Self.putQuads(&indices, base: base)
        written += 1
        assert(vertices.count == sizeBefore + Self.vertexFloatsPerSegment, "one ribbon is eight vertices")
        return true
    }

    /// World-space dashes of dashM on, dashM off along a-b, each through `append`.
    ///
    /// Dashes are geometry: each is its own ribbon and costs one segment of the budget. The pattern is laid
    /// in world metres, so dashes shorten with distance like everything else in the picture. False when any
    /// dash was dropped for the budget; the rest are still offered, so every one that is not drawn is counted.
    ///
    /// `phaseM` is how far into the pattern `a` already is. A caller that walks a polyline passes the length
    /// walked so far, and the pattern then runs on through the corners.
    /// ⚠️ Without it every call starts with a dash at `a`, so a ring whose edges are shorter than `dashM`
    /// comes out solid and no longer reads as dashed.
    ///
    /// One call writes at most 64 dashes. A line longer than 64 periods gets longer dashes rather than an
    /// undrawn tail: a boundary that stops short says something false, a coarser dash does not.
    /// An end that is not a number or a `dashM` that is not positive is asserted and draws nothing (true).
    mutating func appendDashed(_ a: F3Vec3, _ b: F3Vec3, dashM: Double, phaseM: Double = 0, widthPt: Double,
                               color: Flight3DColor, applyFade: Bool, vertices: inout [Float],
                               indices: inout [UInt32]) -> Bool {
        let along = b - a
        let lengthM = along.length
        let valid = lengthM.isFinite && dashM.isFinite && dashM > 0 && phaseM.isFinite
        assert(valid, "a dashed line has finite ends, a positive dash length and a finite phase")
        guard valid, lengthM > 0 else { return true }

        var offsetM = phaseM.truncatingRemainder(dividingBy: 2 * dashM)
        if offsetM < 0 { offsetM += 2 * dashM }
        let patternM = offsetM + lengthM
        let dash = max(dashM, patternM / Double(2 * Self.maxDashesPerCall))
        let count = min(Self.maxDashesPerCall, Int((patternM / (2 * dash)).rounded(.up)))
        assert(count <= Self.maxDashesPerCall && dash >= dashM, "the loop below is bounded and no dash is shortened")

        var allDrawn = true
        for k in 0 ..< count {
            let startM = max(Double(k) * 2 * dash - offsetM, 0)
            let endM = min(Double(k) * 2 * dash - offsetM + dash, lengthM)
            if endM <= startM { continue }
            let drawn = append(a + along.scaled(startM / lengthM), a + along.scaled(endM / lengthM), widthPt: widthPt,
                               color: color, applyFade: applyFade, vertices: &vertices, indices: &indices)
            allDrawn = allDrawn && drawn
        }
        return allDrawn
    }

    /// The two ends of the part of a-b inside the view volume, in NDC; nil when no part is.
    ///
    /// The volume is the frustum between the near and far planes, widened sideways to the guard band. The
    /// cut is made in clip space, where the segment is still straight in every coordinate, so a cut end is
    /// a point of the original line and not an approximation of one.
    private func visibleEnds(_ a: F3Vec3, _ b: F3Vec3) -> (from: End, to: End)? {
        let ca = viewProjection.transform(a), cb = viewProjection.transform(b)
        let g = Self.guardBandNdc
        var span = Span()
        let inside = span.keep(ca.w - Self.minClipW, cb.w - Self.minClipW)
            && span.keep(ca.z, cb.z)
            && span.keep(ca.w - ca.z, cb.w - cb.z)
            && span.keep(g * ca.w - ca.x, g * cb.w - cb.x)
            && span.keep(g * ca.w + ca.x, g * cb.w + cb.x)
            && span.keep(g * ca.w - ca.y, g * cb.w - cb.y)
            && span.keep(g * ca.w + ca.y, g * cb.w + cb.y)
        guard inside, span.t0 < span.t1 else { return nil }
        assert(span.t0 >= 0 && span.t1 <= 1, "a cut never lengthens a segment")
        guard let from = Self.end(ca, cb, at: span.t0), let to = Self.end(ca, cb, at: span.t1) else { return nil }
        assert(from.t < to.t, "the ends keep the order of a and b")
        return (from, to)
    }

    /// The point of the clip-space segment at `t`, divided by its w. nil when it has no finite place (a
    /// matrix that is not a number): the caller then draws nothing.
    private static func end(_ ca: F3Clip, _ cb: F3Clip, at t: Double) -> End? {
        assert(t >= 0 && t <= 1, "an end lies on the segment")
        assert(!(ca.w < minClipW && cb.w < minClipW), "a segment wholly behind the eye never reaches the divide")
        let w = ca.w + (cb.w - ca.w) * t
        guard w > 0 else { return nil }
        let x = (ca.x + (cb.x - ca.x) * t) / w, y = (ca.y + (cb.y - ca.y) * t) / w
        let z = (ca.z + (cb.z - ca.z) * t) / w
        guard x.isFinite, y.isFinite, z.isFinite else { return nil }
        // A cut end sits ON a plane, so rounding can leave it a hair outside. The depth must not be, and the
        // guard band only keeps its promise to the Float if nothing is.
        let g = guardBandNdc
        return End(x: min(max(x, -g), g), y: min(max(y, -g), g), z: min(max(z, 0), 1), t: t)
    }

    /// `color` as the solid shader would show it at world point `p`: mixed toward the haze colour by
    /// min(fade, hazeMax), alpha thinned by the ring term. The shader cannot do this for a ribbon, because
    /// a ribbon's vertices no longer say where in the world they are.
    private func faded(_ color: Flight3DColor, at p: F3Vec3) -> Flight3DColor {
        let f = fade.terms(x: p.x, y: p.y)
        let mix = Float(min(max(min(max(f.haze, f.ring), fade.hazeMax), 0), 1))
        assert(mix >= 0 && mix <= 1, "a mix is a share")
        assert(f.ring >= 0 && f.ring <= 1, "the ring thins a line and never thickens it")
        return Flight3DColor(r: color.r + (hazeColor.r - color.r) * mix, g: color.g + (hazeColor.g - color.g) * mix,
                             b: color.b + (hazeColor.b - color.b) * mix, a: color.a * Float(1 - f.ring))
    }

    /// The four vertices across one end, left to right of a -> b: outer feather (alpha 0), core edge, core
    /// edge, outer feather (alpha 0). `nx`, `ny` are the NDC offset of one pixel along the normal.
    private static func putEnd(_ out: inout [Float], _ end: End, nx: Double, ny: Double, corePx: Double,
                               outerPx: Double, _ color: Flight3DColor) {
        put(&out, end, nx * outerPx, ny * outerPx, color, alpha: 0)
        put(&out, end, nx * corePx, ny * corePx, color, alpha: color.a)
        put(&out, end, -nx * corePx, -ny * corePx, color, alpha: color.a)
        put(&out, end, -nx * outerPx, -ny * outerPx, color, alpha: 0)
    }

    /// One vertex: the end moved sideways by an NDC offset. Narrowing to Float happens here and not before.
    private static func put(_ out: inout [Float], _ end: End, _ offsetX: Double, _ offsetY: Double,
                            _ color: Flight3DColor, alpha: Float) {
        out.append(Float(end.x + offsetX))
        out.append(Float(end.y + offsetY))
        out.append(Float(end.z))
        out.append(color.r)
        out.append(color.g)
        out.append(color.b)
        out.append(alpha)
        out.append(0)
    }

    /// Three quads between the four vertices of each end, every triangle counter-clockwise in NDC. Ribbon
    /// batches are drawn without culling, so the winding is a courtesy to whoever changes that.
    private static func putQuads(_ out: inout [UInt32], base: UInt32) {
        let perEnd = UInt32(verticesPerSegment / 2)
        for quad in 0 ..< perEnd - 1 {
            let near = base + quad, far = near + perEnd
            out.append(near)
            out.append(near + 1)
            out.append(far + 1)
            out.append(near)
            out.append(far + 1)
            out.append(far)
        }
    }

    private static func isFinite(_ p: F3Vec3) -> Bool { p.x.isFinite && p.y.isFinite && p.z.isFinite }
}
