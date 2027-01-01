import Foundation
@testable import ATCTranscribe

/// The frame description drawn in software, one pixel at a time, so that a picture can be checked by number
/// on a machine with no GPU.
///
/// The renderer on the device holds no drawing decision: it uploads a `Flight3DFrame` and draws its batches
/// in order with the state each one names. This type does the same from the same description, so an
/// assertion on a pixel here is an assertion on what the device is told to draw. It is the instrument of the
/// picture tests, and `Flight3DSoftRasterTests` pins every convention below on frames made by hand.
///
/// # What is copied from the renderer
///
/// - The vertex stage runs in Float on the matrix of the batch's uniform block (block 0 for world space,
///   block 1 for clip space): the numbers the GPU is given. Matrices are column-major.
/// - Clip space is Metal's: +y up, depth 0 at the near plane and 1 at the far plane. A triangle is clipped
///   to the near plane before the divide; a fragment beyond the far plane is dropped.
/// - Front face = counter-clockwise in NDC with +y up; `cull` drops the face it names.
/// - A pixel is sampled at its centre, and an edge through a centre belongs to one triangle only (the
///   top-left rule), so two triangles that share an edge never blend a pixel twice.
/// - Depth is a Float buffer cleared to 1, compared less-or-equal, and written only by a batch that both
///   tests and writes (the renderer's untested depth state never writes).
/// - Colour and world position are interpolated perspective-correct; `aux` is flat and comes from the FIRST
///   vertex of the triangle (Metal's provoking vertex).
/// - A fragment's output is premultiplied. A terrain batch stores it as it is (its alpha is always 1); every
///   solid batch, opaque or not, stores `src + dst x (1 - src.a)`, because both solid pipelines blend.
/// - A batch whose index range passes its source is skipped, and a frame composed for another scene epoch
///   draws the clear colour only. Both are what the renderer does.
///
/// # What is not copied
///
/// One sample per pixel (the device resolves `Flight3DLimits.rasterSampleCount`), no rounding to 8 bits, and
/// `fwidth` as a forward difference one pixel right and one pixel down on the triangle's own plane (a GPU
/// differences inside a 2 x 2 block). So compare with a tolerance, and not on the edge of a triangle.
///
/// ⚠️ `terrainFragment` and `solidFragment` are a COPY of `UI/Flight3D/Flight3DShaders.metal`, and the
/// Python tool that draws the dumps holds a third. A change to the shader that is not made in all three
/// leaves the picture tests checking a picture the device no longer draws.
struct Flight3DSoftRaster {

    /// A drawable pixel: column and row counted from the top-left corner. It is sampled at its centre.
    typealias Pixel = (x: Int, y: Int)

    /// What the attachments hold at one pixel once every batch has been drawn.
    struct Sample {
        /// The colour attachment, display-encoded. Alpha stays 1 over a clear colour whose alpha is 1.
        var color: Flight3DColor
        /// The depth attachment: 0 near, 1 far, and 1 where nothing wrote.
        var depth: Float
        /// Product of `1 - alpha` over the airspace-volume fragments that passed the depth test: the share of
        /// what lies behind the airspace fills that still reaches the eye.
        var transmission: Double
        /// Fragments that reached the colour attachment, of any batch.
        var fragmentCount: Int
        fileprivate var kindBits: UInt8

        /// True when a batch of this kind put a fragment on the pixel. Something drawn later may cover it.
        func drew(_ kind: Flight3DBatchKind) -> Bool { kindBits & Flight3DSoftRaster.bit(kind) != 0 }
    }

    /// One uniform block by field name, in the shader's own words. The default value is the block the engine
    /// writes for clip-space batches: identity matrix, haze and ring fade off, everything else zero.
    ///
    /// Reading and writing both go through `Flight3DUniformSlot`, so a hand-made frame and the dump can only
    /// disagree with the renderer about a field if that one table is wrong.
    struct Uniforms: Equatable {
        var viewProjection = F3Mat4.identity
        var fadeCentreX = 0.0
        var fadeCentreY = 0.0
        var hazeDistanceM = 1.0
        var hazeMax = 0.0
        var ringStartM = 1.0e30
        var ringEndM = 2.0e30
        var contourIntervalM = 1.0
        var contourStrength = 0.0
        var gridSpacingEastM = 0.0
        var gridSpacingNorthM = 0.0
        var gridStrength = 0.0
        var lineHalfWidthPx = 0.0
        var cautionAtOrAboveM = 0.0
        var warningAtOrAboveM = 0.0
        var awareOn = 0.0
        var awareMix = 0.0
        var hazeColor = Flight3DColor(r: 0, g: 0, b: 0, a: 1)
        var hatchPeriodPx = 0.0
        var gridColor = Flight3DColor(r: 0, g: 0, b: 0, a: 1)
        var contourGateLo = 0.0
        var cautionColor = Flight3DColor(r: 0, g: 0, b: 0, a: 1)
        var hatchLow = 0.0
        var warningColor = Flight3DColor(r: 0, g: 0, b: 0, a: 1)

        init() {}

        /// Block `block` of a frame's uniform array. A float the array does not hold reads as 0, so a frame
        /// with no blocks draws nothing instead of trapping the test run.
        init(reading floats: [Float], block: Int) {
            assert(block >= 0 && block < Flight3DLimits.uniformBlockCount, "a frame has blocks 0 and 1")
            let base = block * Flight3DLimits.uniformBlockFloats
            func at(_ offset: Int) -> Float {
                let index = base + offset
                return index >= 0 && index < floats.count ? floats[index] : 0
            }
            func value(_ slot: Int, _ part: Int) -> Double { Double(at(slot + part)) }
            func color(_ slot: Int) -> Flight3DColor { Flight3DColor(r: at(slot), g: at(slot + 1), b: at(slot + 2), a: 1) }
            let m = (0 ..< Flight3DSoftRaster.matrixFloats).map { value(Flight3DUniformSlot.viewProjection, $0) }
            viewProjection = F3Mat4(c0r0: m[0], c0r1: m[1], c0r2: m[2], c0r3: m[3],
                                    c1r0: m[4], c1r1: m[5], c1r2: m[6], c1r3: m[7],
                                    c2r0: m[8], c2r1: m[9], c2r2: m[10], c2r3: m[11],
                                    c3r0: m[12], c3r1: m[13], c3r2: m[14], c3r3: m[15])
            fadeCentreX = value(Flight3DUniformSlot.fade, 0)
            fadeCentreY = value(Flight3DUniformSlot.fade, 1)
            hazeDistanceM = value(Flight3DUniformSlot.fade, 2)
            hazeMax = value(Flight3DUniformSlot.fade, 3)
            ringStartM = value(Flight3DUniformSlot.ring, 0)
            ringEndM = value(Flight3DUniformSlot.ring, 1)
            contourIntervalM = value(Flight3DUniformSlot.ring, 2)
            contourStrength = value(Flight3DUniformSlot.ring, 3)
            gridSpacingEastM = value(Flight3DUniformSlot.grid, 0)
            gridSpacingNorthM = value(Flight3DUniformSlot.grid, 1)
            gridStrength = value(Flight3DUniformSlot.grid, 2)
            lineHalfWidthPx = value(Flight3DUniformSlot.grid, 3)
            cautionAtOrAboveM = value(Flight3DUniformSlot.aware, 0)
            warningAtOrAboveM = value(Flight3DUniformSlot.aware, 1)
            awareOn = value(Flight3DUniformSlot.aware, 2)
            awareMix = value(Flight3DUniformSlot.aware, 3)
            hazeColor = color(Flight3DUniformSlot.hazeColor)
            hatchPeriodPx = value(Flight3DUniformSlot.hazeColor, 3)
            gridColor = color(Flight3DUniformSlot.gridColor)
            contourGateLo = value(Flight3DUniformSlot.gridColor, 3)
            cautionColor = color(Flight3DUniformSlot.cautionColor)
            hatchLow = value(Flight3DUniformSlot.cautionColor, 3)
            warningColor = color(Flight3DUniformSlot.warningColor)
        }

        /// Writes the block the way the engine does, narrowing to Float here. An array too short for the
        /// block is left untouched.
        func write(into floats: inout [Float], block: Int) {
            assert(block >= 0 && block < Flight3DLimits.uniformBlockCount, "a frame has blocks 0 and 1")
            let base = block * Flight3DLimits.uniformBlockFloats
            guard base >= 0, floats.count >= base + Flight3DLimits.uniformBlockFloats else { return }
            func put(_ slot: Int, _ a: Double, _ b: Double, _ c: Double, _ d: Double) {
                floats[base + slot] = Float(a)
                floats[base + slot + 1] = Float(b)
                floats[base + slot + 2] = Float(c)
                floats[base + slot + 3] = Float(d)
            }
            func put(_ slot: Int, _ color: Flight3DColor, _ fourth: Double) {
                put(slot, Double(color.r), Double(color.g), Double(color.b), fourth)
            }
            viewProjection.write(into: &floats, at: base + Flight3DUniformSlot.viewProjection)
            put(Flight3DUniformSlot.fade, fadeCentreX, fadeCentreY, hazeDistanceM, hazeMax)
            put(Flight3DUniformSlot.ring, ringStartM, ringEndM, contourIntervalM, contourStrength)
            put(Flight3DUniformSlot.grid, gridSpacingEastM, gridSpacingNorthM, gridStrength, lineHalfWidthPx)
            put(Flight3DUniformSlot.aware, cautionAtOrAboveM, warningAtOrAboveM, awareOn, awareMix)
            put(Flight3DUniformSlot.hazeColor, hazeColor, hatchPeriodPx)
            put(Flight3DUniformSlot.gridColor, gridColor, contourGateLo)
            put(Flight3DUniformSlot.cautionColor, cautionColor, hatchLow)
            put(Flight3DUniformSlot.warningColor, warningColor, 0)
        }
    }

    // MARK: - Set-up

    /// The folder `dump(to:)` writes into. Unset (the usual case) means no test writes a file.
    static let dumpDirectoryVariable = "OBELISK_FRAME_DUMP_DIR"

    /// Screen triangles are filed by the tiles they touch, so a pixel only meets the triangles near it and a
    /// probe grid over a real scene stays quick in a debug build.
    private static let tilePx = 32
    /// At or behind the eye a vertex has no place on screen; the near clip leaves none with a perspective
    /// camera, so this only refuses a matrix that is not a camera.
    private static let minClipW = 1.0e-6
    private static let minAreaPx2 = 1.0e-12
    /// A triangle cut by one plane has at most four corners.
    private static let maxClippedCorners = 4
    fileprivate static let matrixFloats = 16

    let frame: Flight3DFrame
    /// Block 0, used by world-space batches, and block 1, used by clip-space batches.
    let worldUniforms: Uniforms
    let clipUniforms: Uniforms

    private let terrain: Flight3DMesh
    private let airspace: Flight3DMesh
    private let palette: Flight3DPalette
    private let isUsable: Bool
    private let matrices: [[Float]]
    private let tileCols: Int
    private let tileRows: Int
    private var triangles: [Triangle] = []
    private var tiles: [[Int32]] = []

    /// A composed frame with the static scene it was composed for.
    init(frame: Flight3DFrame, scene: Flight3DStaticScene) {
        self.init(frame: frame, terrain: scene.terrain, airspace: scene.airspace.mesh, palette: scene.palette,
                  uploadedEpoch: scene.epoch)
    }

    /// A frame with the two static meshes its batches may name; for frames made by hand. `uploadedEpoch` is
    /// the epoch of those meshes: nil means they are the frame's own. When it differs from `frame.epoch` no
    /// batch is drawn, because the renderer presents a cleared picture rather than draw a frame over the
    /// buffers of another scene.
    init(frame: Flight3DFrame, terrain: Flight3DMesh = .empty, airspace: Flight3DMesh = .empty,
         palette: Flight3DPalette = .make(.day), uploadedEpoch: Int? = nil) {
        self.frame = frame
        self.terrain = terrain
        self.airspace = airspace
        self.palette = palette
        worldUniforms = Uniforms(reading: frame.uniforms, block: 0)
        clipUniforms = Uniforms(reading: frame.uniforms, block: 1)
        matrices = (0 ..< Flight3DLimits.uniformBlockCount).map { block in
            let start = block * Flight3DLimits.uniformBlockFloats + Flight3DUniformSlot.viewProjection
            return (0 ..< Self.matrixFloats).map { start + $0 < frame.uniforms.count ? frame.uniforms[start + $0] : 0 }
        }
        isUsable = (uploadedEpoch ?? frame.epoch) == frame.epoch && frame.widthPx > 0 && frame.heightPx > 0
        tileCols = isUsable ? (frame.widthPx + Self.tilePx - 1) / Self.tilePx : 0
        tileRows = isUsable ? (frame.heightPx + Self.tilePx - 1) / Self.tilePx : 0
        tiles = [[Int32]](repeating: [], count: tileCols * tileRows)
        guard isUsable else { return }
        for index in frame.batches.indices { rasterise(batchAt: index) }
    }

    // MARK: - Reading a pixel

    /// Draws every batch, in order, at the centre of one pixel. A pixel outside the frame holds the clear
    /// colour, depth 1 and full transmission.
    func sample(atPx pixel: Pixel) -> Sample {
        var out = Sample(color: frame.clearColor, depth: 1, transmission: 1, fragmentCount: 0, kindBits: 0)
        guard isUsable, pixel.x >= 0, pixel.y >= 0, pixel.x < frame.widthPx, pixel.y < frame.heightPx else { return out }
        let x = Double(pixel.x) + 0.5, y = Double(pixel.y) + 0.5
        var held = RGBA(frame.clearColor)
        for id in tiles[(pixel.y / Self.tilePx) * tileCols + pixel.x / Self.tilePx] {
            let triangle = triangles[Int(id)]
            let batch = frame.batches[triangle.batch]
            guard let weights = Self.coverage(triangle, x, y) else { continue }
            let z = weights.a * triangle.a.z + weights.b * triangle.b.z + weights.c * triangle.c.z
            guard z >= 0, z <= 1 else { continue }
            let depth = Float(z)
            if batch.depthTest && depth > out.depth { continue }
            let source = fragment(triangle, batch, weights, x, y)
            held = (batch.kind == .terrain ? source : source.over(held)).stored
            if batch.depthTest && batch.depthWrite { out.depth = depth }
            if batch.kind == .airspaceVolume { out.transmission *= 1 - source.a }
            out.fragmentCount += 1
            out.kindBits |= Self.bit(batch.kind)
        }
        assert(out.depth >= 0 && out.depth <= 1, "only a fragment inside the depth range writes depth")
        assert(out.fragmentCount > 0 || out.kindBits == 0, "a kind is recorded only with its fragment")
        out.color = held.color
        return out
    }

    func color(atPx pixel: Pixel) -> Flight3DColor { sample(atPx: pixel).color }

    func transmission(atPx pixel: Pixel) -> Double { sample(atPx: pixel).transmission }

    func depth(atPx pixel: Pixel) -> Float { sample(atPx: pixel).depth }

    /// The pixel a world-space vertex at this point is drawn in, and the depth it is drawn at: the same
    /// Float vertex stage and the same block 0 matrix as the batches. nil in front of the near plane,
    /// beyond the far plane, or off the frame.
    func project(_ world: F3Vec3) -> (px: Pixel, depth: Float)? {
        let clip = Self.vertexStage(matrices[0], Float(world.x), Float(world.y), Float(world.z))
        guard isUsable, clip.w > Self.minClipW, clip.z >= 0, clip.z <= clip.w else { return nil }
        let at = screen(clip)
        guard at.x >= 0, at.y >= 0, at.x < Double(frame.widthPx), at.y < Double(frame.heightPx) else { return nil }
        return ((Int(at.x), Int(at.y)), Float(at.z))
    }

    /// True when something drawn at this world point by a depth-tested batch would be seen: it is on the
    /// frame and no nearer depth has been written over its pixel.
    ///
    /// ⚠️ A point exactly ON a drawn surface is a tie that a fraction of a pixel decides either way, here as
    /// on the GPU. Ask about a point lifted off the surface, as everything drawn on the ground is.
    func passesDepthTest(_ world: F3Vec3) -> Bool {
        guard let hit = project(world) else { return false }
        return hit.depth <= depth(atPx: hit.px)
    }

    /// The largest difference over red, green and blue: the number a tolerance is stated in.
    static func maxDifference(_ a: Flight3DColor, _ b: Flight3DColor) -> Float {
        max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
    }

    // MARK: - Geometry

    /// Straight or premultiplied as its use says. Double, so that many blended layers lose nothing.
    private struct RGBA {
        var r: Double
        var g: Double
        var b: Double
        var a: Double

        init(r: Double, g: Double, b: Double, a: Double) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        init(_ c: Flight3DColor) { self.init(r: Double(c.r), g: Double(c.g), b: Double(c.b), a: Double(c.a)) }

        static func + (x: RGBA, y: RGBA) -> RGBA { RGBA(r: x.r + y.r, g: x.g + y.g, b: x.b + y.b, a: x.a + y.a) }
        func scaled(_ k: Double) -> RGBA { RGBA(r: r * k, g: g * k, b: b * k, a: a * k) }
        func scaledRGB(_ k: Double) -> RGBA { RGBA(r: r * k, g: g * k, b: b * k, a: a) }
        /// The shader's `mix` on red, green and blue; alpha is not touched.
        func mixedRGB(_ to: Flight3DColor, _ t: Double) -> RGBA {
            RGBA(r: r + (Double(to.r) - r) * t, g: g + (Double(to.g) - g) * t, b: b + (Double(to.b) - b) * t, a: a)
        }
        /// Premultiplied source over what the attachment holds.
        func over(_ held: RGBA) -> RGBA { self + held.scaled(1 - a) }
        /// What a unorm attachment keeps of a value written to it.
        var stored: RGBA {
            RGBA(r: Flight3DSoftRaster.unit(r), g: Flight3DSoftRaster.unit(g), b: Flight3DSoftRaster.unit(b),
                 a: Flight3DSoftRaster.unit(a))
        }
        var color: Flight3DColor { Flight3DColor(r: Float(r), g: Float(g), b: Float(b), a: Float(a)) }
    }

    /// A vertex after the vertex stage: clip position, and the varyings that are interpolated.
    private struct ClipVertex {
        var clip: F3Clip
        var color: RGBA
        var world: F3Vec3

        /// The point a share `t` of the way to `other`. Varyings are linear in clip space, so the new corner
        /// the near clip makes carries exactly what the uncut triangle has there.
        func toward(_ other: ClipVertex, _ t: Double) -> ClipVertex {
            ClipVertex(clip: F3Clip(x: clip.x + (other.clip.x - clip.x) * t, y: clip.y + (other.clip.y - clip.y) * t,
                                    z: clip.z + (other.clip.z - clip.z) * t, w: clip.w + (other.clip.w - clip.w) * t),
                       color: color.scaled(1 - t) + other.color.scaled(t),
                       world: world.scaled(1 - t) + other.world.scaled(t))
        }
    }

    /// One corner of a screen triangle: pixels from the top-left corner with y down, depth 0...1, and 1 / w
    /// for the perspective-correct weights.
    private struct Corner {
        var x: Double
        var y: Double
        var z: Double
        var invW: Double
        var color: RGBA
        var world: F3Vec3
    }

    /// Corners are stored clockwise on screen whatever winding was drawn, so one inside test serves both faces.
    private struct Triangle {
        var a: Corner
        var b: Corner
        var c: Corner
        var aux: Double
        var batch: Int
    }

    private struct Weights {
        var a: Double
        var b: Double
        var c: Double
    }

    private func sourceMesh(_ source: Flight3DMeshSource) -> Flight3DMesh {
        switch source {
        case .terrain: return terrain
        case .airspace: return airspace
        case .dynamic: return Flight3DMesh(vertices: frame.dynamicVertices, indices: frame.dynamicIndices)
        }
    }

    /// `u.viewProjection * float4(p, 1)` in Float, as the vertex function computes it.
    private static func vertexStage(_ m: [Float], _ x: Float, _ y: Float, _ z: Float) -> F3Clip {
        F3Clip(x: Double(m[0] * x + m[4] * y + m[8] * z + m[12]), y: Double(m[1] * x + m[5] * y + m[9] * z + m[13]),
               z: Double(m[2] * x + m[6] * y + m[10] * z + m[14]), w: Double(m[3] * x + m[7] * y + m[11] * z + m[15]))
    }

    /// nil for an index that names no vertex of the mesh: the triangle is not drawn.
    private static func vertex(_ mesh: Flight3DMesh, _ index: UInt32, _ matrix: [Float]) -> (at: ClipVertex, aux: Double)? {
        let base = Int(index) * Flight3DLimits.vertexFloats
        guard base + Flight3DLimits.vertexFloats <= mesh.vertices.count else { return nil }
        let x = mesh.vertices[base], y = mesh.vertices[base + 1], z = mesh.vertices[base + 2]
        let color = RGBA(r: Double(mesh.vertices[base + 3]), g: Double(mesh.vertices[base + 4]),
                         b: Double(mesh.vertices[base + 5]), a: Double(mesh.vertices[base + 6]))
        let world = F3Vec3(x: Double(x), y: Double(y), z: Double(z))
        return (ClipVertex(clip: vertexStage(matrix, x, y, z), color: color, world: world), Double(mesh.vertices[base + 7]))
    }

    /// True when all three are outside the same side of the view volume, so nothing of the triangle shows.
    private static func sharesAnOutside(_ a: F3Clip, _ b: F3Clip, _ c: F3Clip) -> Bool {
        (a.x > a.w && b.x > b.w && c.x > c.w) || (a.x < -a.w && b.x < -b.w && c.x < -c.w)
            || (a.y > a.w && b.y > b.w && c.y > c.w) || (a.y < -a.w && b.y < -b.w && c.y < -c.w)
            || (a.z > a.w && b.z > b.w && c.z > c.w) || (a.z < 0 && b.z < 0 && c.z < 0)
    }

    /// One edge of the near clip (depth >= 0): its start when that is in front, then the crossing.
    private static func appendClipped(_ from: ClipVertex, _ to: ClipVertex, into out: inout [ClipVertex]) {
        let fromIn = from.clip.z >= 0, toIn = to.clip.z >= 0
        if fromIn { out.append(from) }
        guard fromIn != toIn else { return }
        out.append(from.toward(to, from.clip.z / (from.clip.z - to.clip.z)))
    }

    private func screen(_ clip: F3Clip) -> (x: Double, y: Double, z: Double) {
        ((clip.x / clip.w * 0.5 + 0.5) * Double(frame.widthPx), (0.5 - clip.y / clip.w * 0.5) * Double(frame.heightPx),
         clip.z / clip.w)
    }

    private func corner(_ v: ClipVertex) -> Corner? {
        guard v.clip.w > Self.minClipW else { return nil }
        let at = screen(v.clip)
        guard at.x.isFinite, at.y.isFinite, at.z.isFinite else { return nil }
        return Corner(x: at.x, y: at.y, z: at.z, invW: 1 / v.clip.w, color: v.color, world: v.world)
    }

    /// Twice the signed area of (from, to, point) in pixels, y down: positive when the three run clockwise
    /// on screen, which is clockwise in NDC too.
    private static func edge(_ from: Corner, _ to: Corner, _ x: Double, _ y: Double) -> Double {
        (to.x - from.x) * (y - from.y) - (to.y - from.y) * (x - from.x)
    }

    /// The vertex stage, the near clip and the screen mapping for every triangle of one batch.
    private mutating func rasterise(batchAt batchIndex: Int) {
        assert(isUsable && batchIndex >= 0 && batchIndex < frame.batches.count, "called once per batch of a usable frame")
        let batch = frame.batches[batchIndex]
        let mesh = sourceMesh(batch.source)
        let end = batch.indexStart + batch.indexCount
        guard batch.indexStart >= 0, batch.indexCount > 0, end <= mesh.indices.count else { return }
        let matrix = matrices[batch.space == .world ? 0 : 1]
        var cut: [ClipVertex] = []
        cut.reserveCapacity(Self.maxClippedCorners)
        for first in stride(from: batch.indexStart, to: end - 2, by: 3) {
            guard let v0 = Self.vertex(mesh, mesh.indices[first], matrix),
                  let v1 = Self.vertex(mesh, mesh.indices[first + 1], matrix),
                  let v2 = Self.vertex(mesh, mesh.indices[first + 2], matrix),
                  !Self.sharesAnOutside(v0.at.clip, v1.at.clip, v2.at.clip) else { continue }
            cut.removeAll(keepingCapacity: true)
            Self.appendClipped(v0.at, v1.at, into: &cut)
            Self.appendClipped(v1.at, v2.at, into: &cut)
            Self.appendClipped(v2.at, v0.at, into: &cut)
            assert(cut.count <= Self.maxClippedCorners, "one plane cannot cut a triangle into more than four corners")
            guard cut.count >= 3 else { continue }
            for k in 1 ..< cut.count - 1 {
                add(cut[0], cut[k], cut[k + 1], aux: v0.aux, batchIndex: batchIndex, cull: batch.cull)
            }
        }
    }

    /// Files one screen triangle under the tiles it touches, unless it is edge-on or its face is culled.
    private mutating func add(_ p0: ClipVertex, _ p1: ClipVertex, _ p2: ClipVertex, aux: Double, batchIndex: Int,
                              cull: Flight3DCull) {
        guard let a = corner(p0), let b = corner(p1), let c = corner(p2) else { return }
        let area = Self.edge(a, b, c.x, c.y)
        guard abs(area) >= Self.minAreaPx2 else { return }
        let isFront = area < 0
        if (cull == .back && !isFront) || (cull == .front && isFront) { return }
        let triangle = isFront ? Triangle(a: a, b: c, c: b, aux: aux, batch: batchIndex)
                               : Triangle(a: a, b: b, c: c, aux: aux, batch: batchIndex)
        assert(Self.edge(triangle.a, triangle.b, triangle.c.x, triangle.c.y) > 0, "stored clockwise on screen")
        let minX = min(a.x, b.x, c.x), maxX = max(a.x, b.x, c.x), minY = min(a.y, b.y, c.y), maxY = max(a.y, b.y, c.y)
        guard maxX >= 0, maxY >= 0, minX <= Double(frame.widthPx), minY <= Double(frame.heightPx) else { return }
        let id = Int32(triangles.count)
        triangles.append(triangle)
        for row in Self.tile(minY, of: tileRows) ... Self.tile(maxY, of: tileRows) {
            for col in Self.tile(minX, of: tileCols) ... Self.tile(maxX, of: tileCols) {
                tiles[row * tileCols + col].append(id)
            }
        }
    }

    private static func tile(_ px: Double, of count: Int) -> Int {
        assert(count > 0 && px.isFinite, "a triangle is filed only on a frame that has pixels, at finite corners")
        return Int(min(max((px / Double(tilePx)).rounded(.down), 0), Double(count - 1)))
    }

    /// The screen-space weights of the three corners at a pixel centre, or nil when the triangle does not
    /// own that centre.
    private static func coverage(_ t: Triangle, _ x: Double, _ y: Double) -> Weights? {
        let ea = edge(t.b, t.c, x, y), eb = edge(t.c, t.a, x, y), ec = edge(t.a, t.b, x, y)
        guard owns(ea, t.b, t.c), owns(eb, t.c, t.a), owns(ec, t.a, t.b) else { return nil }
        let area = ea + eb + ec
        guard area > 0 else { return nil }
        assert(ea >= 0 && eb >= 0 && ec >= 0, "a centre the triangle owns has no negative weight")
        return Weights(a: ea / area, b: eb / area, c: ec / area)
    }

    /// The top-left rule for a clockwise triangle with y down: a centre exactly on an edge is inside only
    /// when that edge is a left edge (it runs up the screen) or a top edge (level, running right).
    private static func owns(_ e: Double, _ from: Corner, _ to: Corner) -> Bool {
        e > 0 || (e == 0 && (to.y < from.y || (to.y == from.y && to.x > from.x)))
    }

    /// The weights anywhere on the triangle's plane, inside it or not: what a derivative needs.
    private static func planeWeights(_ t: Triangle, _ x: Double, _ y: Double) -> Weights {
        let ea = edge(t.b, t.c, x, y), eb = edge(t.c, t.a, x, y), ec = edge(t.a, t.b, x, y)
        let area = ea + eb + ec
        return Weights(a: ea / area, b: eb / area, c: ec / area)
    }

    /// Perspective-correct colour and world position for screen-space weights.
    private static func varyings(_ t: Triangle, _ w: Weights) -> (color: RGBA, world: F3Vec3) {
        let qa = w.a * t.a.invW, qb = w.b * t.b.invW, qc = w.c * t.c.invW
        let k = 1 / (qa + qb + qc)
        return (t.a.color.scaled(qa * k) + t.b.color.scaled(qb * k) + t.c.color.scaled(qc * k),
                t.a.world.scaled(qa * k) + t.b.world.scaled(qb * k) + t.c.world.scaled(qc * k))
    }

    // MARK: - Fragment stage

    /// The premultiplied output of the batch's fragment function at a pixel centre.
    private func fragment(_ t: Triangle, _ batch: Flight3DBatch, _ w: Weights, _ x: Double, _ y: Double) -> RGBA {
        let uniforms = batch.space == .world ? worldUniforms : clipUniforms
        let here = Self.varyings(t, w)
        switch batch.shader {
        case .solid:
            return Self.solidFragment(color: here.color, world: here.world, uniforms)
        case .terrain:
            let right = Self.varyings(t, Self.planeWeights(t, x + 1, y)).world
            let down = Self.varyings(t, Self.planeWeights(t, x, y + 1)).world
            return Self.terrainFragment(color: here.color, world: here.world, dWorldDx: right - here.world,
                                        dWorldDy: down - here.world, aux: t.aux, positionX: x, positionY: y, uniforms)
        }
    }

    /// `flight3dTerrainFragment`, statement for statement; the bare numbers are the shader's own.
    private static func terrainFragment(color: RGBA, world: F3Vec3, dWorldDx: F3Vec3, dWorldDy: F3Vec3, aux: Double,
                                        positionX: Double, positionY: Double, _ u: Uniforms) -> RGBA {
        var rgb = color
        let interval = max(u.contourIntervalM, 1), east = max(u.gridSpacingEastM, 1), north = max(u.gridSpacingNorthM, 1)
        let c = world.z / interval, gxc = world.x / east, gyc = world.y / north
        let cw = fwidth(dWorldDx.z, dWorldDy.z) / interval
        let gxw = fwidth(dWorldDx.x, dWorldDy.x) / east
        let gyw = fwidth(dWorldDx.y, dWorldDy.y) / north
        if u.awareOn > 0.5 {
            let stroke = step(0.5, fract((positionX + positionY) / max(u.hatchPeriodPx, 1)))
            if aux >= u.warningAtOrAboveM {
                rgb = rgb.mixedRGB(u.warningColor, u.awareMix)
            } else if aux >= u.cautionAtOrAboveM {
                rgb = rgb.mixedRGB(u.cautionColor, u.awareMix * (u.hatchLow + (1 - u.hatchLow) * stroke))
            }
        }
        let gate = smoothstep(u.contourGateLo, u.contourGateLo * 10, cw) * step(0.5, abs(c))
        rgb = rgb.scaledRGB(1 - u.contourStrength * gate * line(c, cw, u.lineHalfWidthPx))
        let grid = max(line(gxc, gxw, u.lineHalfWidthPx), line(gyc, gyw, u.lineHalfWidthPx))
        rgb = rgb.mixedRGB(u.gridColor, u.gridStrength * grid)
        rgb = rgb.mixedRGB(u.hazeColor, max(haze(world, u), ring(world, u)))
        return RGBA(r: rgb.r, g: rgb.g, b: rgb.b, a: 1)
    }

    /// `flight3dSolidFragment`: haze on the colour, the ring fade on alpha, premultiplied out.
    private static func solidFragment(color: RGBA, world: F3Vec3, _ u: Uniforms) -> RGBA {
        let rgb = color.mixedRGB(u.hazeColor, haze(world, u))
        let a = color.a * (1 - ring(world, u))
        return RGBA(r: rgb.r * a, g: rgb.g * a, b: rgb.b * a, a: a)
    }

    private static func ring(_ world: F3Vec3, _ u: Uniforms) -> Double {
        smoothstep(u.ringStartM, u.ringEndM, distance(world, u))
    }

    private static func haze(_ world: F3Vec3, _ u: Uniforms) -> Double {
        let q = distance(world, u) / max(u.hazeDistanceM, 1)
        return min(1 - exp(-q * q), u.hazeMax)
    }

    private static func distance(_ world: F3Vec3, _ u: Uniforms) -> Double {
        ((world.x - u.fadeCentreX) * (world.x - u.fadeCentreX) + (world.y - u.fadeCentreY) * (world.y - u.fadeCentreY)).squareRoot()
    }

    /// `flight3dLine`: coverage of a line at every integer value of c, constant width in pixels, fading out
    /// before it aliases.
    private static func line(_ c: Double, _ w: Double, _ halfWidthPx: Double) -> Double {
        let px = abs(fract(c - 0.5) - 0.5) / max(w, 1e-9)
        let coverage = 1 - smoothstep(halfWidthPx - 0.5, halfWidthPx + 0.5, px)
        return coverage * (1 - smoothstep(0.25, 0.5, w))
    }

    /// |d/dx| + |d/dy| from the two forward differences. A plane seen so edge-on that its neighbour pixel is
    /// past its horizon has no finite difference; it is given the largest one, which draws no line.
    private static func fwidth(_ dx: Double, _ dy: Double) -> Double {
        let sum = abs(dx) + abs(dy)
        return sum.isFinite ? sum : .greatestFiniteMagnitude
    }

    private static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = unit((x - e0) / (e1 - e0))
        return t * t * (3 - 2 * t)
    }

    private static func step(_ edge: Double, _ x: Double) -> Double { x < edge ? 0 : 1 }

    private static func fract(_ x: Double) -> Double { x - x.rounded(.down) }

    /// Clamp to 0...1, written so that a NaN becomes 0 and never reaches a pixel.
    fileprivate static func unit(_ v: Double) -> Double { v > 0 ? (v < 1 ? v : 1) : 0 }

    fileprivate static func bit(_ kind: Flight3DBatchKind) -> UInt8 {
        switch kind {
        case .terrain: return 1
        case .trafficSolid: return 2
        case .ownshipSolid: return 4
        case .airspaceVolume: return 8
        case .ghosts: return 16
        case .ribbonsTested: return 32
        case .ribbonsOnTop: return 64
        }
    }

    // MARK: - Frame dump

    private struct DumpFile: Encodable {
        let width: Int
        let height: Int
        let clearColor: [Double]
        let viewProjection: [Double]
        let uniforms: DumpUniforms
        let batches: [DumpBatch]
        let labels: [DumpLabel]
    }

    private struct DumpUniforms: Encodable {
        let fadeCentre: [Double]
        let hazeDistanceM: Double
        let hazeMax: Double
        let ringStartM: Double
        let ringEndM: Double
        let contourIntervalM: Double
        let contourStrength: Double
        let contourGateLo: Double
        let gridSpacingEastM: Double
        let gridSpacingNorthM: Double
        let gridStrength: Double
        let lineHalfWidthPx: Double
        let awareOn: Double
        let cautionAtOrAboveM: Double
        let warningAtOrAboveM: Double
        let awareMix: Double
        let hatchPeriodPx: Double
        let hatchLow: Double
        let hazeColor: [Double]
        let gridColor: [Double]
        let cautionColor: [Double]
        let warningColor: [Double]
        let eye: [Double]
    }

    /// `null` has to be WRITTEN for a clip-space batch; a synthesised optional would leave the key out.
    private struct DumpShader: Encodable {
        let name: String?

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            if let name { try container.encode(name) } else { try container.encodeNil() }
        }
    }

    private struct DumpBatch: Encodable {
        let name: String
        let primitive: String
        let depthTest: Bool
        let depthWrite: Bool
        let blend: String
        let cull: String
        let stride: Int
        let space: String
        let shader: DumpShader
        let vertices: String
        let indices: String
    }

    private struct DumpLabel: Encodable {
        let x: Double
        let y: Double
        let text: String
        let color: [Double]
    }

    /// Writes `<directory>/<name>.json` for the Python tool that draws a frame as a PNG, and returns where.
    /// Does nothing and returns nil unless a directory is given: by `directory`, or else by the environment
    /// variable `OBELISK_FRAME_DUMP_DIR`, so an ordinary test run writes no file.
    ///
    /// One JSON batch per batch the renderer would draw, with only the vertices that batch uses (an airspace
    /// volume does not drag the whole airspace mesh along). `uniforms` is block 0 by field name, which is
    /// what the tool shades world-space batches with; it draws clip-space batches unshaded, as block 1 makes
    /// the shader do. `labels` are placed in pixels: `pxPerPt` is the viewport's scale.
    @discardableResult
    func dump(to name: String, labels: [Flight3DLabel] = [], pxPerPt: Double = 1, directory: String? = nil) throws -> URL? {
        let asked = directory ?? ProcessInfo.processInfo.environment[Self.dumpDirectoryVariable]
        guard let folder = asked, !folder.isEmpty else { return nil }
        let folderURL = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let u = worldUniforms
        let uniforms = DumpUniforms(
            fadeCentre: [u.fadeCentreX, u.fadeCentreY].map(Self.json), hazeDistanceM: Self.json(u.hazeDistanceM),
            hazeMax: Self.json(u.hazeMax), ringStartM: Self.json(u.ringStartM), ringEndM: Self.json(u.ringEndM),
            contourIntervalM: Self.json(u.contourIntervalM), contourStrength: Self.json(u.contourStrength),
            contourGateLo: Self.json(u.contourGateLo), gridSpacingEastM: Self.json(u.gridSpacingEastM),
            gridSpacingNorthM: Self.json(u.gridSpacingNorthM), gridStrength: Self.json(u.gridStrength),
            lineHalfWidthPx: Self.json(u.lineHalfWidthPx), awareOn: Self.json(u.awareOn),
            cautionAtOrAboveM: Self.json(u.cautionAtOrAboveM), warningAtOrAboveM: Self.json(u.warningAtOrAboveM),
            awareMix: Self.json(u.awareMix), hatchPeriodPx: Self.json(u.hatchPeriodPx), hatchLow: Self.json(u.hatchLow),
            hazeColor: Self.rgb(u.hazeColor), gridColor: Self.rgb(u.gridColor), cautionColor: Self.rgb(u.cautionColor),
            warningColor: Self.rgb(u.warningColor), eye: [frame.eye.x, frame.eye.y, frame.eye.z].map(Self.json))
        let file = DumpFile(
            width: frame.widthPx, height: frame.heightPx,
            clearColor: Self.rgb(frame.clearColor) + [Self.json(Double(frame.clearColor.a))],
            viewProjection: matrices[0].map { Self.json(Double($0)) }, uniforms: uniforms,
            batches: isUsable ? frame.batches.compactMap(dumpBatch) : [],
            labels: labels.map { dumpLabel($0, pxPerPt: pxPerPt) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let url = folderURL.appendingPathComponent(name + ".json")
        try encoder.encode(file).write(to: url)
        return url
    }

    /// nil for a batch the renderer skips. A triangle that names a missing vertex is left out, as it is
    /// left undrawn here.
    private func dumpBatch(_ batch: Flight3DBatch) -> DumpBatch? {
        let mesh = sourceMesh(batch.source)
        let end = batch.indexStart + batch.indexCount
        guard batch.indexStart >= 0, batch.indexCount > 0, end <= mesh.indices.count else { return nil }
        var renumbered: [UInt32: UInt32] = [:]
        var vertices: [UInt32] = []
        var indices: [UInt32] = []
        for first in stride(from: batch.indexStart, to: end - 2, by: 3) {
            let corners = mesh.indices[first ..< first + 3]
            guard corners.allSatisfy({ (Int($0) + 1) * Flight3DLimits.vertexFloats <= mesh.vertices.count }) else { continue }
            for old in corners {
                if let new = renumbered[old] { indices.append(new); continue }
                let new = UInt32(renumbered.count)
                renumbered[old] = new
                indices.append(new)
                let base = Int(old) * Flight3DLimits.vertexFloats
                vertices.append(contentsOf: mesh.vertices[base ..< base + Flight3DLimits.vertexFloats].map(\.bitPattern))
            }
        }
        assert(indices.count % 3 == 0, "whole triangles only")
        assert(vertices.count == renumbered.count * Flight3DLimits.vertexFloats, "one vertex per new index")
        let shader: String? = batch.shader == .terrain ? "terrain" : (batch.space == .world ? "haze" : nil)
        return DumpBatch(name: batch.kind.rawValue, primitive: "triangles", depthTest: batch.depthTest,
                         depthWrite: batch.depthWrite, blend: batch.blend.rawValue, cull: batch.cull.rawValue,
                         stride: Flight3DLimits.vertexFloats, space: batch.space.rawValue, shader: DumpShader(name: shader),
                         vertices: Self.base64(vertices), indices: Self.base64(indices))
    }

    /// The screen colours the dim kinds with `labelDim` and the rest with `labelText`; the dump does the same.
    private func dumpLabel(_ label: Flight3DLabel, pxPerPt: Double) -> DumpLabel {
        let isDim = label.kind == .trafficOld || label.kind == .airspace || label.kind == .rangeRing
        return DumpLabel(x: Self.json(Double(label.xPt) * pxPerPt), y: Self.json(Double(label.yPt) * pxPerPt),
                         text: label.text, color: Self.rgb(isDim ? palette.labelDim : palette.labelText))
    }

    /// Little-endian 32-bit words, whatever the machine.
    private static func base64(_ words: [UInt32]) -> String {
        words.map(\.littleEndian).withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString()
    }

    private static func rgb(_ c: Flight3DColor) -> [Double] { [Double(c.r), Double(c.g), Double(c.b)].map(json) }

    /// JSON has no infinity and no NaN. A threshold that is never reached is written as the largest Float.
    private static func json(_ value: Double) -> Double {
        guard !value.isNaN else { return 0 }
        let limit = Double(Float.greatestFiniteMagnitude)
        return min(max(value, -limit), limit)
    }
}
