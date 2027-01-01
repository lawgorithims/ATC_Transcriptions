import Foundation

// The frame description: plain numbers that say what one drawn frame is. The core fills it, the platform
// renderer copies it to the GPU, and the test rasteriser draws the same description in software, so a picture
// can be checked without a GPU. Nothing in it is a Metal type.

struct Flight3DColor: Equatable, Sendable {          // straight alpha, display-encoded 0...1
    var r: Float
    var g: Float
    var b: Float
    var a: Float

    init(r: Float, g: Float, b: Float, a: Float) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    /// 0xRRGGBB. Bits above the low 24 are asserted and ignored.
    init(hex: UInt32, alpha: Float) {
        assert(hex <= 0xFF_FFFF, "a colour is written 0xRRGGBB")
        self.init(r: Float((hex >> 16) & 0xFF) / 255, g: Float((hex >> 8) & 0xFF) / 255,
                  b: Float(hex & 0xFF) / 255, a: alpha)
    }

    func withAlpha(_ a: Float) -> Flight3DColor { Flight3DColor(r: r, g: g, b: b, a: a) }

    /// rgb x k, clamped 0...1. Alpha is kept: shading a surface does not make it more or less see-through.
    func scaled(_ k: Float) -> Flight3DColor {
        Flight3DColor(r: Self.unit(r * k), g: Self.unit(g * k), b: Self.unit(b * k), a: a)
    }

    /// Written so that a NaN becomes 0 rather than passing through to a vertex.
    private static func unit(_ v: Float) -> Float { v > 0 ? (v < 1 ? v : 1) : 0 }
}

/// Interleaved vertices (Flight3DLimits.vertexFloats each: x y z r g b a aux) and UInt32 indices.
/// aux = raw terrain cell height in metres on terrain vertices; 0 elsewhere.
struct Flight3DMesh: Equatable, Sendable {
    var vertices: [Float]
    var indices: [UInt32]
    var vertexCount: Int { vertices.count / Flight3DLimits.vertexFloats }
    static let empty = Flight3DMesh(vertices: [], indices: [])
}

enum Flight3DMeshSource: String, Sendable { case terrain, airspace, dynamic }
enum Flight3DShader: String, Sendable {
    case terrain                                     // awareness, contours, grid, haze; always opaque
    case solid                                       // vertex colour with haze and ring fade; premultiplied out
}
/// Both store `out = src + dst x (1 - src.a)` with `src` premultiplied, so a solid whose alpha the ring fade has
/// lowered thins out under either. `opaque` says the batch is meant to hide what is behind it and writes depth.
enum Flight3DBlend: String, Sendable { case opaque, alpha }
enum Flight3DCull: String, Sendable { case none, back, front }
enum Flight3DSpace: String, Sendable {
    case world                                       // uniform block 0: the frame's viewProjection
    case clip                                        // uniform block 1: identity; vertices are NDC with w = 1
}
enum Flight3DBatchKind: String, Sendable {
    case terrain, trafficSolid, ownshipSolid, airspaceVolume, ghosts, ribbonsTested, ribbonsOnTop
}

/// One indexed draw of triangles. Depth compare is lessEqual against a buffer cleared to 1.
struct Flight3DBatch: Equatable, Sendable {
    var kind: Flight3DBatchKind
    var source: Flight3DMeshSource
    var shader: Flight3DShader
    var blend: Flight3DBlend
    var depthTest: Bool
    var depthWrite: Bool
    var cull: Flight3DCull
    var space: Flight3DSpace
    var indexStart: Int                              // into the source's indices; index values are vertex
    var indexCount: Int                              // numbers within the same source
}

/// Float offsets inside one uniform block. The .metal struct has the same fields in the same order.
///
/// ⚠️ These numbers are the layout of a struct in another language. Moving one here without moving the
/// field in the shader draws nonsense with no compile error; the shader contract test pins the pair.
enum Flight3DUniformSlot {
    static let viewProjection = 0                    // 16 floats
    static let fade = 16                             // centreX, centreY, hazeDistanceM, hazeMax
    static let ring = 20                             // ringStartM, ringEndM, contourIntervalM, contourStrength
    static let grid = 24                             // spacingEastM, spacingNorthM, gridStrength, lineHalfWidthPx
    static let aware = 28                            // cautionAtOrAboveM, warningAtOrAboveM, on (0|1), mix
    static let hazeColor = 32                        // r, g, b, hatchPeriodPx
    static let gridColor = 36                        // r, g, b, contourGateLo
    static let cautionColor = 40                     // r, g, b, hatchLow (caution mix between hatch strokes)
    static let warningColor = 44                     // r, g, b, 0
    static let used = 48                             // floats 48..<64 are zero
}

struct Flight3DFrameStats: Equatable, Sendable {
    var maxScreenSpeedPtPerS: Double                 // largest on-screen speed since the previous composed frame
    var isAnimating: Bool                            // time alone will change the next frame
    var droppedLineSegments: Int
    static let idle = Flight3DFrameStats(maxScreenSpeedPtPerS: 0, isAnimating: false, droppedLineSegments: 0)
}

/// Everything one drawn frame needs. A renderer that uploads `dynamicVertices`/`dynamicIndices`, binds the static
/// meshes of scene `epoch`, and draws `batches` in order with the stated state and uniform block draws the picture.
/// Arrays keep their capacity between frames; compose never grows them past the Flight3DLimits caps.
struct Flight3DFrame: Sendable {
    var epoch: Int
    var widthPx: Int
    var heightPx: Int
    var clearColor: Flight3DColor                    // depth clears to 1
    var viewProjection: F3Mat4                       // Double; block 0 holds it narrowed
    var eye: F3Vec3
    var uniforms: [Float]                            // uniformBlockCount x uniformBlockFloats
    var batches: [Flight3DBatch]
    var dynamicVertices: [Float]
    var dynamicIndices: [UInt32]
    var stats: Flight3DFrameStats

    /// Reserves every array to its cap once.
    ///
    /// `uniforms` is not only reserved but filled with zeros to its full size, because the blocks are written
    /// in place by offset and the floats past `Flight3DUniformSlot.used` must be zero. The other three start
    /// empty and are refilled each frame with `removeAll(keepingCapacity: true)`.
    init() {
        epoch = 0
        widthPx = 0
        heightPx = 0
        clearColor = Flight3DColor(r: 0, g: 0, b: 0, a: 1)
        viewProjection = .identity
        eye = F3Vec3(x: 0, y: 0, z: 0)
        uniforms = [Float](repeating: 0, count: Flight3DLimits.uniformBlockCount * Flight3DLimits.uniformBlockFloats)
        batches = []
        dynamicVertices = []
        dynamicIndices = []
        stats = .idle
        batches.reserveCapacity(Flight3DLimits.maxBatches)
        dynamicVertices.reserveCapacity(Flight3DLimits.maxDynamicVertices * Flight3DLimits.vertexFloats)
        dynamicIndices.reserveCapacity(Flight3DLimits.maxDynamicIndices)
        assert(uniforms.count == Flight3DLimits.uniformBlockCount * Flight3DLimits.uniformBlockFloats,
               "both uniform blocks exist from the start")
        assert(dynamicVertices.capacity >= Flight3DLimits.maxDynamicVertices * Flight3DLimits.vertexFloats
               && dynamicIndices.capacity >= Flight3DLimits.maxDynamicIndices,
               "a frame never allocates after this")
    }
}

enum Flight3DLabelKind: Int, Sendable {              // rawValue = priority, lower first
    case ownshipState = 0, ownEcho, traffic, trafficOld, airspaceSafety, airspace, rangeRing
    /// ownshipState, ownEcho, traffic, trafficOld, airspaceSafety: kept on screen during fast camera motion,
    /// when the rest are hidden. They say what a symbol IS; the others only name things.
    var isCritical: Bool {
        switch self {
        case .ownshipState, .ownEcho, .traffic, .trafficOld, .airspaceSafety: return true
        case .airspace, .rangeRing: return false
        }
    }
}

struct Flight3DLabel: Equatable, Sendable {
    var id: String
    var text: String
    var kind: Flight3DLabelKind
    var xPt: Int                                     // top-left of the text box, whole view points
    var yPt: Int
    var slot: Int                                    // 0 right, 1 left, 2 above, 3 below (kept for hysteresis)
}
