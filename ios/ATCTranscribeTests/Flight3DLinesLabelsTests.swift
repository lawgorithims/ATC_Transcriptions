import XCTest
@testable import ATCTranscribe

/// The ribbon writer and the label layout: the two places where the core hands the screen finished
/// positions instead of world geometry.
///
/// No shader touches a line after `Flight3DRibbonWriter`: its vertices go to the GPU already divided by w.
/// So everything a line can get wrong is wrong here or nowhere, and none of it shows in a code review: an
/// end behind the eye that is divided instead of clipped draws a line across the whole picture; a width
/// computed before the divide thins with distance; a feather with alpha left on doubles the width. Each test
/// reads the vertices back and measures them in pixels against a projection done by hand.
///
/// The label tests pin the three promises the screen relies on: boxes never overlap and never sit under the
/// chrome, positions are whole points, and a label does not change sides while its side is free.
final class Flight3DLinesLabelsTests: XCTestCase {

    // MARK: Fixtures

    private struct Vertex {
        var x: Double
        var y: Double
        var z: Double
        var color: Flight3DColor
        var aux: Float
    }

    private struct Pixel {
        var x: Double
        var y: Double
        static func - (a: Pixel, b: Pixel) -> Pixel { Pixel(x: a.x - b.x, y: a.y - b.y) }
        func dot(_ o: Pixel) -> Double { x * o.x + y * o.y }
        func cross(_ o: Pixel) -> Double { x * o.y - y * o.x }
        var length: Double { (x * x + y * y).squareRoot() }
    }

    /// A deterministic stream of numbers in 0..<1, so a failure can be run again.
    private struct Lcg {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / 9_007_199_254_740_992
        }
        mutating func next(in range: ClosedRange<Double>) -> Double {
            range.lowerBound + (range.upperBound - range.lowerBound) * next()
        }
    }

    /// Landscape, 2 pixels per point: 1,600 x 1,200 px.
    private let wide = Flight3DViewport(widthPt: 800, heightPt: 600, scale: 2, topInsetPt: 0, bottomInsetPt: 0)
    /// An upright phone, 3 pixels per point: a pixel is a different share of NDC across than up.
    private let tall = Flight3DViewport(widthPt: 393, heightPt: 852, scale: 3, topInsetPt: 0, bottomInsetPt: 0)
    private let eye = F3Vec3(x: 0, y: 0, z: 1_000)
    private let nearM = 10.0
    private let farM = 200_000.0
    private let white = Flight3DColor(r: 1, g: 1, b: 1, a: 1)
    private let haze = Flight3DColor(r: 0.2, g: 0.4, b: 0.6, a: 1)
    /// The scene's own fade distances, centred under the eye.
    private let sceneFade = Flight3DFade(centreX: 0, centreY: 0,
                                         hazeDistanceM: Flight3DLimits.hazeDistanceNm * Flight3DGeo.metersPerNm,
                                         hazeMax: Flight3DLimits.hazeMax,
                                         ringStartM: Flight3DLimits.fadeRingStartNm * Flight3DGeo.metersPerNm,
                                         ringEndM: Flight3DLimits.fadeRingEndNm * Flight3DGeo.metersPerNm)

    /// The eye 1,000 m up at the origin. With yaw 0 and no pitch it looks north, level, so a point's depth
    /// is its y and the near plane is the plane y = 10.
    private func matrix(_ viewport: Flight3DViewport, yawDeg: Double = 0, pitchDownDeg: Double = 0) -> F3Mat4 {
        Flight3DProjection.perspective(fovYDeg: Flight3DProjection.fovYDeg(aspect: viewport.aspect), aspect: viewport.aspect,
                                       nearM: nearM, farM: farM)
            * Flight3DProjection.view(eye: eye, yawDeg: yawDeg, pitchDownDeg: pitchDownDeg)
    }

    private func writer(_ viewport: Flight3DViewport, yawDeg: Double = 0, pitchDownDeg: Double = 0) -> Flight3DRibbonWriter {
        Flight3DRibbonWriter(viewProjection: matrix(viewport, yawDeg: yawDeg, pitchDownDeg: pitchDownDeg), viewport: viewport,
                             fade: sceneFade, hazeColor: haze)
    }

    private func vertices(_ raw: [Float]) -> [Vertex] {
        XCTAssertEqual(raw.count % Flight3DLimits.vertexFloats, 0, "whole vertices only")
        return stride(from: 0, to: raw.count - raw.count % Flight3DLimits.vertexFloats, by: Flight3DLimits.vertexFloats).map {
            Vertex(x: Double(raw[$0]), y: Double(raw[$0 + 1]), z: Double(raw[$0 + 2]),
                   color: Flight3DColor(r: raw[$0 + 3], g: raw[$0 + 4], b: raw[$0 + 5], a: raw[$0 + 6]), aux: raw[$0 + 7])
        }
    }

    /// The vertices in groups of eight: one ribbon each, four across the first end then four across the second.
    private func ribbons(_ raw: [Float]) -> [[Vertex]] {
        let all = vertices(raw)
        XCTAssertEqual(all.count % 8, 0, "a ribbon is eight vertices")
        return stride(from: 0, to: all.count - all.count % 8, by: 8).map { Array(all[$0 ..< $0 + 8]) }
    }

    /// Drawable pixels, origin bottom-left, y up (the direction NDC runs).
    private func pixel(_ v: Vertex, _ viewport: Flight3DViewport) -> Pixel {
        Pixel(x: (v.x * 0.5 + 0.5) * Double(viewport.widthPx), y: (v.y * 0.5 + 0.5) * Double(viewport.heightPx))
    }

    /// The middle of one end of a ribbon (0 or 1): where the line itself is.
    private func centre(_ ribbon: [Vertex], end: Int, _ viewport: Flight3DViewport) -> Pixel {
        let a = pixel(ribbon[end * 4 + 1], viewport), b = pixel(ribbon[end * 4 + 2], viewport)
        return Pixel(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
    }

    /// A world point projected by hand: the divide the writer is supposed to have done.
    private func projected(_ p: F3Vec3, _ viewport: Flight3DViewport, yawDeg: Double = 0, pitchDownDeg: Double = 0) -> Vertex {
        let c = matrix(viewport, yawDeg: yawDeg, pitchDownDeg: pitchDownDeg).transform(p)
        return Vertex(x: c.x / c.w, y: c.y / c.w, z: c.z / c.w, color: white, aux: 0)
    }

    private func append(_ w: inout Flight3DRibbonWriter, _ a: F3Vec3, _ b: F3Vec3, widthPt: Double = 2,
                        color: Flight3DColor? = nil, applyFade: Bool = false, _ v: inout [Float], _ i: inout [UInt32]) -> Bool {
        w.append(a, b, widthPt: widthPt, color: color ?? white, applyFade: applyFade, vertices: &v, indices: &i)
    }

    // MARK: Ribbons

    func testRibbonWidthInPixelsIsConstantAtAnyDepth() {
        let widthPt = 3.0
        var segments: [(F3Vec3, F3Vec3)] = []
        for d in [200.0, 2_000, 20_000, 150_000] {
            segments.append((F3Vec3(x: -d / 10, y: d, z: 1_000), F3Vec3(x: d / 10, y: d, z: 1_000)))
            segments.append((F3Vec3(x: d / 20, y: d, z: 1_000 - d / 10), F3Vec3(x: d / 20, y: d, z: 1_000 + d / 10)))
            segments.append((F3Vec3(x: -d / 10, y: d, z: 1_000 - d / 20), F3Vec3(x: d / 8, y: d * 1.2, z: 1_000 + d / 10)))
        }
        // One line that runs away from the eye: its two ends are 300 times apart in depth.
        segments.append((F3Vec3(x: 100, y: 300, z: 950), F3Vec3(x: 100, y: 90_000, z: 950)))

        for viewport in [wide, tall] {
            let corePx = widthPt * viewport.scale
            let outerPx = corePx + 2 * Flight3DLimits.featherPx
            var w = writer(viewport)
            var raw: [Float] = [], indices: [UInt32] = []
            for (a, b) in segments {
                XCTAssertTrue(append(&w, a, b, widthPt: widthPt, &raw, &indices))
            }
            let all = ribbons(raw)
            XCTAssertEqual(all.count, segments.count, "every one of these lines is in view")
            for (n, ribbon) in all.enumerated() {
                let along = centre(ribbon, end: 1, viewport) - centre(ribbon, end: 0, viewport)
                XCTAssertGreaterThan(along.length, 1, "line \(n) has a length on screen")
                for end in 0 ... 1 {
                    let o = end * 4
                    let core = pixel(ribbon[o + 1], viewport) - pixel(ribbon[o + 2], viewport)
                    let outer = pixel(ribbon[o], viewport) - pixel(ribbon[o + 3], viewport)
                    XCTAssertEqual(core.length, corePx, accuracy: 0.01, "line \(n), end \(end): \(widthPt) pt wide at any depth")
                    XCTAssertEqual(outer.length, outerPx, accuracy: 0.01, "and one pixel of feather each side")
                    XCTAssertEqual(core.dot(along) / along.length, 0, accuracy: 0.01, "the width is across the line, in pixels")
                    XCTAssertGreaterThan(along.cross(core), 0, "the first vertex across an end is on the line's left")
                }
            }
        }
        XCTAssertEqual(Flight3DLimits.featherPx, 1, "the feather is one pixel")
    }

    func testFeatherOuterAlphaZero() {
        let amber = Flight3DColor(r: 1, g: 0.58, b: 0, a: 0.8)
        var w = writer(wide)
        var raw: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(append(&w, F3Vec3(x: -300, y: 4_000, z: 900), F3Vec3(x: 500, y: 6_000, z: 1_300), color: amber, &raw, &indices))
        let ribbon = ribbons(raw)[0]
        for i in [0, 3, 4, 7] {
            XCTAssertEqual(ribbon[i].color.a, 0, "vertex \(i) is the outside of the feather: fully clear")
        }
        for i in [1, 2, 5, 6] {
            XCTAssertEqual(ribbon[i].color.a, 0.8, "vertex \(i) is a core edge: the line's own alpha")
        }
        for v in ribbon {
            XCTAssertEqual(v.color.withAlpha(1), amber.withAlpha(1), "the feather fades alpha, never the colour")
            XCTAssertEqual(v.aux, 0, "aux is terrain's; zero everywhere else")
        }
        // Three quads: feather, core, feather. Only the middle one is opaque from edge to edge.
        XCTAssertEqual(indices.count, 18)
        let quads = stride(from: 0, to: 18, by: 6).map { Set(indices[$0 ..< $0 + 6]) }
        XCTAssertEqual(quads, [[0, 1, 4, 5], [1, 2, 5, 6], [2, 3, 6, 7]])
    }

    func testThreeQuadsCounterClockwiseIndexedFromTheArraysOwnBase() {
        // Three vertices of something else are already in the array: the glyphs are written before the lines.
        var raw = [Float](repeating: 0.5, count: 3 * Flight3DLimits.vertexFloats)
        var indices: [UInt32] = [0, 1, 2]
        var w = writer(wide)
        XCTAssertTrue(append(&w, F3Vec3(x: -300, y: 4_000, z: 900), F3Vec3(x: 500, y: 6_000, z: 1_300), &raw, &indices))
        XCTAssertTrue(append(&w, F3Vec3(x: 200, y: 3_000, z: 1_100), F3Vec3(x: 200, y: 3_000, z: 400), &raw, &indices))
        XCTAssertEqual(raw.count, (3 + 16) * Flight3DLimits.vertexFloats)
        XCTAssertEqual(Array(raw[0 ..< 24]), [Float](repeating: 0.5, count: 24), "what was there is not touched")
        XCTAssertEqual(indices.count, 3 + 36)
        XCTAssertEqual(Array(indices[0 ..< 3]), [0, 1, 2])
        XCTAssertEqual(indices[3 ..< 21].min(), 3, "index values are vertex numbers in the shared array")
        XCTAssertEqual(indices[3 ..< 21].max(), 10)
        XCTAssertEqual(indices[21 ..< 39].min(), 11)
        XCTAssertEqual(indices[21 ..< 39].max(), 18)
        let all = vertices(raw)
        for t in stride(from: 3, to: indices.count, by: 3) {
            let p = pixel(all[Int(indices[t])], wide), q = pixel(all[Int(indices[t + 1])], wide), r = pixel(all[Int(indices[t + 2])], wide)
            XCTAssertGreaterThan((q - p).cross(r - p), 0, "triangle at index \(t) is counter-clockwise with y up")
        }
    }

    func testNearPlaneClipKeepsVisiblePart() {
        // Ten metres right of the eye and five below it, from 3 km ahead to 2 km behind.
        let ahead = F3Vec3(x: 10, y: 3_000, z: 995), behind = F3Vec3(x: 10, y: -2_000, z: 995)
        XCTAssertLessThan(matrix(wide).transform(behind).w, 0, "this end is behind the eye")
        let wantAhead = pixel(projected(ahead, wide), wide)
        let wantCut = pixel(projected(F3Vec3(x: 10, y: nearM, z: 995), wide), wide)

        for (a, b, aheadEnd) in [(ahead, behind, 0), (behind, ahead, 1)] {
            var w = writer(wide)
            var raw: [Float] = [], indices: [UInt32] = []
            XCTAssertTrue(append(&w, a, b, &raw, &indices))
            XCTAssertEqual(w.written, 1, "the part in front of the eye is drawn")
            XCTAssertEqual(w.dropped, 0)
            let ribbon = ribbons(raw)[0]
            let gotAhead = centre(ribbon, end: aheadEnd, wide), gotCut = centre(ribbon, end: 1 - aheadEnd, wide)
            XCTAssertEqual(gotAhead.x, wantAhead.x, accuracy: 0.01, "the end in view is where it projects")
            XCTAssertEqual(gotAhead.y, wantAhead.y, accuracy: 0.01)
            XCTAssertEqual(gotCut.x, wantCut.x, accuracy: 0.01, "the other end is cut where the line meets the near plane")
            XCTAssertEqual(gotCut.y, wantCut.y, accuracy: 0.01)
            for i in 0 ..< 4 {
                XCTAssertEqual(ribbon[(1 - aheadEnd) * 4 + i].z, 0, accuracy: 1e-6, "the cut end is ON the near plane")
            }
            for v in ribbon {
                XCTAssertTrue(v.x.isFinite && v.y.isFinite && v.z.isFinite)
                XCTAssertGreaterThan(v.x, 0, "the line is right of the eye all along: no end is mirrored through it")
                XCTAssertLessThan(v.y, 0.01, "and below the horizon all along")
            }
        }

        // Thirty metres to the side the line leaves the near plane six half-screens out. It is cut at the
        // guard band instead, and the part on screen is still the same straight line.
        let side = F3Vec3(x: 30, y: 3_000, z: 995), sideBehind = F3Vec3(x: 30, y: -2_000, z: 995)
        var w = writer(wide)
        var raw: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(append(&w, side, sideBehind, &raw, &indices))
        let ribbon = ribbons(raw)[0]
        let from = centre(ribbon, end: 0, wide), to = centre(ribbon, end: 1, wide)
        XCTAssertEqual((ribbon[5].x + ribbon[6].x) / 2, 4, accuracy: 1e-3, "cut at the guard band, four half-screens out")
        XCTAssertGreaterThan(ribbon[5].z, 0.01, "which is beyond the near plane")
        let onLine = pixel(projected(F3Vec3(x: 30, y: 500, z: 995), wide), wide)
        XCTAssertEqual((to - from).cross(onLine - from) / (to - from).length, 0, accuracy: 0.01,
                       "a point of the world line still lies on the drawn one")

        // A matrix with no near plane at all (depth is a constant 0, w is the distance north). The cut is
        // then where w falls to 1e-4, so the divide never meets a zero or a negative w.
        let noNearPlane = F3Mat4(c0r0: 1, c0r1: 0, c0r2: 0, c0r3: 0, c1r0: 0, c1r1: 0, c1r2: 0, c1r3: 1,
                                 c2r0: 0, c2r1: 1, c2r2: 0, c2r3: 0, c3r0: 0, c3r1: 0, c3r2: 0, c3r3: 0)
        var bare = Flight3DRibbonWriter(viewProjection: noNearPlane, viewport: wide, fade: sceneFade, hazeColor: haze)
        var bareRaw: [Float] = []
        XCTAssertTrue(append(&bare, F3Vec3(x: 1e-5, y: 2, z: 0), F3Vec3(x: 1e-5, y: -2, z: 0), &bareRaw, &indices))
        XCTAssertEqual(bare.written, 1)
        let cut = ribbons(bareRaw)[0]
        XCTAssertEqual((cut[5].x + cut[6].x) / 2, 1e-5 / 1e-4, accuracy: 1e-6, "x / w at w = 1e-4")
        XCTAssertTrue(cut.allSatisfy { $0.x.isFinite && $0.y.isFinite && abs($0.x) < 1 })
    }

    func testSegmentBehindEyeWritesNothing() {
        let nothing: [(F3Vec3, F3Vec3, String)] = [
            (F3Vec3(x: 50, y: -100, z: 1_000), F3Vec3(x: -300, y: -5_000, z: 1_200), "both ends behind the eye"),
            (F3Vec3(x: 1, y: 2, z: 1_000), F3Vec3(x: -1, y: 8, z: 1_001), "nearer than the near plane"),
            (F3Vec3(x: 0, y: 250_000, z: 1_000), F3Vec3(x: 5_000, y: 300_000, z: 1_000), "beyond the far plane"),
            (F3Vec3(x: 50_000, y: 1_000, z: 1_000), F3Vec3(x: 60_000, y: 2_000, z: 1_000), "far off to the right"),
            (F3Vec3(x: 0, y: 1_000, z: 50_000), F3Vec3(x: 100, y: 1_200, z: 60_000), "far overhead"),
            (F3Vec3(x: -50_000, y: -1_000, z: 1_000), F3Vec3(x: -50_000, y: 9_000, z: 1_000), "crossing the eye's plane, out to the left"),
            (F3Vec3(x: 0, y: 50_000, z: 1_000), F3Vec3(x: 0.001, y: 50_000, z: 1_000), "a millimetre long, 50 km away"),
            (F3Vec3(x: 40, y: 900, z: 1_010), F3Vec3(x: 40, y: 900, z: 1_010), "no length at all"),
        ]
        var w = writer(wide)
        var raw: [Float] = [], indices: [UInt32] = []
        for (a, b, what) in nothing {
            XCTAssertTrue(append(&w, a, b, &raw, &indices), "\(what): nothing to draw is not a failure")
            XCTAssertTrue(raw.isEmpty && indices.isEmpty, "\(what): nothing is written")
        }
        XCTAssertEqual(w.written, 0)
        XCTAssertEqual(w.dropped, 0, "a line with nothing to draw does not use the budget and is not reported as dropped")

        XCTAssertTrue(w.appendDashed(nothing[0].0, nothing[0].1, dashM: 400, widthPt: 2, color: white, applyFade: true,
                                     vertices: &raw, indices: &indices))
        XCTAssertTrue(raw.isEmpty, "a dashed line behind the eye writes nothing either")
        XCTAssertEqual(w.written + w.dropped, 0)
    }

    func testVerticesAreNdcWithUnitW() {
        let yaw = 30.0, pitch = 20.0, widthPt = 3.0
        var rng = Lcg(state: 20_240_607)
        var w = writer(wide, yawDeg: yaw, pitchDownDeg: pitch)
        var raw: [Float] = [], indices: [UInt32] = []
        let offered = 500
        for n in 0 ..< offered {
            // Most are scene-sized and land anywhere, also behind the eye; every fifth is short and close.
            let reach = n % 5 == 0 ? 500.0 : 150_000.0
            let a = F3Vec3(x: rng.next(in: -reach ... reach), y: rng.next(in: -reach ... reach), z: rng.next(in: -2_000 ... 20_000))
            let b = F3Vec3(x: rng.next(in: -reach ... reach), y: rng.next(in: -reach ... reach), z: rng.next(in: -2_000 ... 20_000))
            XCTAssertTrue(append(&w, a, b, widthPt: widthPt, &raw, &indices), "the budget is far from spent")
        }
        XCTAssertTrue(w.written > 50 && w.written < offered, "some of these are in view and some are not: \(w.written)")
        XCTAssertEqual(raw.count, w.written * 8 * Flight3DLimits.vertexFloats)
        XCTAssertEqual(indices.count, w.written * 18)

        // The centre line stays inside the guard band; the edges reach out half a width and a feather more.
        let edgePx = widthPt * wide.scale / 2 + Flight3DLimits.featherPx
        let bandX = 4 + edgePx * 2 / Double(wide.widthPx) + 1e-6, bandY = 4 + edgePx * 2 / Double(wide.heightPx) + 1e-6
        let all = vertices(raw)
        for v in all {
            XCTAssertTrue(v.x.isFinite && v.y.isFinite && v.z.isFinite, "no vertex is infinite or not a number")
            XCTAssertLessThanOrEqual(abs(v.x), bandX, "x is NDC inside a guard band of +-4")
            XCTAssertLessThanOrEqual(abs(v.y), bandY, "y is NDC inside a guard band of +-4")
            XCTAssertTrue(v.z >= 0 && v.z <= 1, "z is Metal depth, 0 at the near plane: \(v.z)")
            XCTAssertEqual(v.aux, 0)
            let drawn = F3Mat4.identity.transform(F3Vec3(x: v.x, y: v.y, z: v.z))
            XCTAssertEqual(drawn, F3Clip(x: v.x, y: v.y, z: v.z, w: 1), "the clip-space block is the identity: w = 1")
        }
        XCTAssertTrue(indices.allSatisfy { Int($0) < all.count })

        // The divide has been done here: a line in view sits at clip.xyz / clip.w, depth included.
        let a = F3Vec3(x: 800, y: 6_000, z: 300), b = F3Vec3(x: 2_500, y: 9_000, z: 50)
        var one = writer(wide, yawDeg: yaw, pitchDownDeg: pitch)
        var oneRaw: [Float] = [], oneIndices: [UInt32] = []
        XCTAssertTrue(append(&one, a, b, &oneRaw, &oneIndices))
        let ribbon = ribbons(oneRaw)[0]
        for (end, world) in [(0, a), (1, b)] {
            let want = projected(world, wide, yawDeg: yaw, pitchDownDeg: pitch)
            XCTAssertTrue(abs(want.x) < 1 && abs(want.y) < 1, "this end is on screen")
            XCTAssertEqual((ribbon[end * 4 + 1].x + ribbon[end * 4 + 2].x) / 2, want.x, accuracy: 1e-6)
            XCTAssertEqual((ribbon[end * 4 + 1].y + ribbon[end * 4 + 2].y) / 2, want.y, accuracy: 1e-6)
            for i in 0 ..< 4 {
                XCTAssertEqual(ribbon[end * 4 + i].z, want.z, accuracy: 1e-6, "all four vertices of an end carry its depth")
            }
        }
    }

    func testBudgetDropsAndCounts() {
        let a = F3Vec3(x: -200, y: 5_000, z: 900), b = F3Vec3(x: 300, y: 5_000, z: 1_100)
        let behindA = F3Vec3(x: 0, y: -500, z: 1_000), behindB = F3Vec3(x: 50, y: -900, z: 1_000)
        let cap = Flight3DLimits.maxRibbonSegments
        var w = writer(wide)
        var raw: [Float] = [], indices: [UInt32] = []
        var accepted = 0
        for n in 0 ..< cap + 5 {
            if n % 1_000 == 0 {
                XCTAssertTrue(append(&w, behindA, behindB, &raw, &indices), "a clipped line never counts")
            }
            if append(&w, a, b, &raw, &indices) {
                accepted += 1
            } else {
                XCTAssertGreaterThanOrEqual(n, cap, "nothing is refused before the cap")
            }
        }
        XCTAssertEqual(accepted, cap)
        XCTAssertEqual(w.written, cap, "6,000 segments and no more")
        XCTAssertEqual(w.dropped, 5, "every line past the cap is counted, so the screen can say how many")
        XCTAssertEqual(raw.count, cap * 8 * Flight3DLimits.vertexFloats, "a refused line writes nothing")
        XCTAssertEqual(indices.count, cap * 18)
        XCTAssertEqual(indices.max(), UInt32(cap * 8 - 1))
        XCTAssertLessThanOrEqual(raw.count, Flight3DLimits.maxDynamicVertices * Flight3DLimits.vertexFloats)
        XCTAssertLessThanOrEqual(indices.count, Flight3DLimits.maxDynamicIndices)
        XCTAssertTrue(append(&w, behindA, behindB, &raw, &indices), "a clipped line is still not a drop once the budget is spent")
        XCTAssertFalse(w.appendDashed(a, b, dashM: 100, widthPt: 2, color: white, applyFade: false, vertices: &raw, indices: &indices))
        XCTAssertEqual(w.dropped, 5 + 3, "each dash that is not drawn is a line that is not drawn")

        // The glyphs share the arrays. When they leave room for two ribbons, the third is dropped, not written past the cap.
        var shared = writer(wide)
        var full = [Float](repeating: 0, count: (Flight3DLimits.maxDynamicVertices - 20) * Flight3DLimits.vertexFloats)
        var fullIndices: [UInt32] = []
        XCTAssertTrue(append(&shared, a, b, &full, &fullIndices))
        XCTAssertTrue(append(&shared, a, b, &full, &fullIndices))
        XCTAssertFalse(append(&shared, a, b, &full, &fullIndices), "8 vertices do not fit in the 4 that are left")
        XCTAssertEqual(full.count, (Flight3DLimits.maxDynamicVertices - 4) * Flight3DLimits.vertexFloats)
        XCTAssertEqual(shared.written, 2)
        XCTAssertEqual(shared.dropped, 1)

        var sharedIndex = writer(wide)
        var few: [Float] = []
        var manyIndices = [UInt32](repeating: 0, count: Flight3DLimits.maxDynamicIndices - 40)
        XCTAssertTrue(append(&sharedIndex, a, b, &few, &manyIndices))
        XCTAssertTrue(append(&sharedIndex, a, b, &few, &manyIndices))
        XCTAssertFalse(append(&sharedIndex, a, b, &few, &manyIndices), "18 indices do not fit in the 4 that are left")
        XCTAssertEqual(manyIndices.count, Flight3DLimits.maxDynamicIndices - 4)
        XCTAssertEqual(few.count, 2 * 8 * Flight3DLimits.vertexFloats)
        XCTAssertEqual(sharedIndex.dropped, 1)
    }

    /// World metres along `a`-`b` of every dash a call wrote, read back from the screen. The line is level
    /// and straight across the view, so screen x is linear in distance along it.
    private func dashSpansM(_ raw: [Float], from a: F3Vec3, to b: F3Vec3) -> [(start: Double, end: Double)] {
        let x0 = pixel(projected(a, wide), wide).x, x1 = pixel(projected(b, wide), wide).x
        let lengthM = (b - a).length
        return ribbons(raw).map { ribbon in
            ((centre(ribbon, end: 0, wide).x - x0) / (x1 - x0) * lengthM, (centre(ribbon, end: 1, wide).x - x0) / (x1 - x0) * lengthM)
        }
    }

    private func dashed(_ a: F3Vec3, _ b: F3Vec3, dashM: Double, phaseM: Double = 0) -> (spans: [(start: Double, end: Double)], written: Int) {
        var w = writer(wide)
        var raw: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(w.appendDashed(a, b, dashM: dashM, phaseM: phaseM, widthPt: 2, color: white, applyFade: false,
                                     vertices: &raw, indices: &indices))
        XCTAssertEqual(indices.count, w.written * 18)
        return (dashSpansM(raw, from: a, to: b), w.written)
    }

    private func assertSpans(_ got: [(start: Double, end: Double)], _ want: [(Double, Double)], _ what: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.count, want.count, "\(what): number of dashes", file: file, line: line)
        for (g, w) in zip(got, want) {
            XCTAssertEqual(g.start, w.0, accuracy: 0.5, "\(what): a dash starts at \(w.0) m", file: file, line: line)
            XCTAssertEqual(g.end, w.1, accuracy: 0.5, "\(what): and ends at \(w.1) m", file: file, line: line)
        }
    }

    func testDashesAreGeometry() {
        // Level, straight across the view, 20 km ahead.
        let a = F3Vec3(x: -2_000, y: 20_000, z: 1_000)
        func along(_ m: Double) -> F3Vec3 { F3Vec3(x: a.x + m, y: a.y, z: a.z) }

        let fourKm = dashed(a, along(4_000), dashM: 400)
        XCTAssertEqual(fourKm.written, 5, "a 4 km line at 400 m is five dashes, each its own ribbon: no shader draws the gaps")
        assertSpans(fourKm.spans, [(0, 400), (800, 1_200), (1_600, 2_000), (2_400, 2_800), (3_200, 3_600)], "4 km")
        for (dash, next) in zip(fourKm.spans, fourKm.spans.dropFirst()) {
            XCTAssertEqual(next.start - dash.end, 400, accuracy: 1, "between two dashes there is a gap as long as a dash")
        }

        assertSpans(dashed(a, along(3_300), dashM: 400).spans, [(0, 400), (800, 1_200), (1_600, 2_000), (2_400, 2_800), (3_200, 3_300)],
                    "the last dash stops where the line does")
        assertSpans(dashed(a, along(3_200), dashM: 400).spans, [(0, 400), (800, 1_200), (1_600, 2_000), (2_400, 2_800)],
                    "a line that ends where a dash would begin gets no empty dash")
        assertSpans(dashed(a, along(300), dashM: 400).spans, [(0, 300)], "shorter than one dash: all of it")

        // The pattern can be entered part-way, so a polyline carries it round its corners.
        assertSpans(dashed(a, along(4_000), dashM: 400, phaseM: 400).spans,
                    [(400, 800), (1_200, 1_600), (2_000, 2_400), (2_800, 3_200), (3_600, 4_000)], "entered at the start of a gap")
        assertSpans(dashed(a, along(2_000), dashM: 400, phaseM: 200).spans, [(0, 200), (600, 1_000), (1_400, 1_800)],
                    "entered in the middle of a dash")
        assertSpans(dashed(a, along(1_000), dashM: 400, phaseM: 800 * 7 + 200).spans, [(0, 200), (600, 1_000)],
                    "the phase is taken round the pattern")

        // Forty 100 m edges. Each restarted at its own start is solid; with the walked length passed on it is dashed.
        var solid = writer(wide), carried = writer(wide)
        var solidRaw: [Float] = [], carriedRaw: [Float] = [], indices: [UInt32] = []
        for edge in 0 ..< 40 {
            let p = along(Double(edge) * 100), q = along(Double(edge + 1) * 100)
            XCTAssertTrue(solid.appendDashed(p, q, dashM: 400, widthPt: 2, color: white, applyFade: false,
                                             vertices: &solidRaw, indices: &indices))
            XCTAssertTrue(carried.appendDashed(p, q, dashM: 400, phaseM: Double(edge) * 100, widthPt: 2, color: white,
                                               applyFade: false, vertices: &carriedRaw, indices: &indices))
        }
        func inkM(_ raw: [Float]) -> Double { dashSpansM(raw, from: a, to: along(4_000)).reduce(0) { $0 + $1.end - $1.start } }
        XCTAssertEqual(inkM(solidRaw), 4_000, accuracy: 5, "without a phase, edges shorter than a dash draw a solid line")
        XCTAssertEqual(inkM(carriedRaw), 2_000, accuracy: 5, "with it the same edges are half ink, half gap")
        XCTAssertEqual(carried.written, 20)

        // One call is at most 64 ribbons. A longer line gets longer dashes, not an undrawn tail.
        let far = F3Vec3(x: -45_000, y: 150_000, z: 1_000), farEnd = F3Vec3(x: 45_000, y: 150_000, z: 1_000)
        var long = writer(wide)
        var longRaw: [Float] = []
        XCTAssertTrue(long.appendDashed(far, farEnd, dashM: 400, widthPt: 2, color: white, applyFade: false,
                                        vertices: &longRaw, indices: &indices))
        XCTAssertEqual(long.written, 64, "90 km at 400 m would be 113 dashes")
        let xEnd = pixel(projected(farEnd, wide), wide).x, xStart = pixel(projected(far, wide), wide).x
        let lastEnd = centre(ribbons(longRaw)[63], end: 1, wide).x
        XCTAssertEqual((lastEnd - xStart) / (xEnd - xStart), 127.0 / 128.0, accuracy: 1e-3,
                       "the 64 dashes are spread over the whole line: it ends with the one gap after the last")
    }

    /// `flight3dHaze` and `flight3dRing` of Flight3DShaders.metal, transcribed in Float as the GPU runs them.
    private func shaderFade(_ fade: Flight3DFade, x: Float, y: Float) -> (haze: Float, ring: Float) {
        let dx = x - Float(fade.centreX), dy = y - Float(fade.centreY)
        let d = (dx * dx + dy * dy).squareRoot()
        let q = d / max(Float(fade.hazeDistanceM), 1)
        let haze = min(1 - exp(-q * q), Float(fade.hazeMax))
        let t = min(max((d - Float(fade.ringStartM)) / Float(fade.ringEndM - fade.ringStartM), 0), 1)
        return (haze, t * t * (3 - 2 * t))
    }

    func testFadeMatchesShaderFormula() {
        let nm = Flight3DGeo.metersPerNm
        var fade = sceneFade
        fade.centreX = 1_200
        fade.centreY = -3_400
        for distanceNm in [0.0, 1, 10, 30, 40.5, 45.9, 46, 47, 50, 53, 54, 55, 60, 120] {
            for bearingDeg in [0.0, 77, 200] {
                let dir = Flight3DLocalFrame.direction(trueDeg: bearingDeg)
                let x = fade.centreX + dir.x * distanceNm * nm, y = fade.centreY + dir.y * distanceNm * nm
                let shader = shaderFade(fade, x: Float(x), y: Float(y))
                XCTAssertEqual(fade.amount(x: x, y: y), Double(max(shader.haze, shader.ring)), accuracy: 2e-4,
                               "terrain fade at \(distanceNm) NM")
                XCTAssertEqual(fade.ringAmount(x: x, y: y), Double(shader.ring), accuracy: 2e-4, "ring at \(distanceNm) NM")
            }
        }
        let c = (x: fade.centreX, y: fade.centreY)
        XCTAssertEqual(fade.amount(x: c.x, y: c.y), 0, "no fade under the aircraft")
        XCTAssertEqual(fade.ringAmount(x: c.x + 46 * nm, y: c.y), 0, "the ring starts at 46 NM")
        XCTAssertEqual(fade.ringAmount(x: c.x, y: c.y - 50 * nm), 0.5, accuracy: 1e-9, "is half way at 50")
        XCTAssertEqual(fade.ringAmount(x: c.x - 54 * nm, y: c.y), 1, "and complete at 54")
        XCTAssertEqual(fade.amount(x: c.x, y: c.y + 54 * nm), 1, "the picture ends in the sky colour")
        XCTAssertEqual(fade.amount(x: c.x + 40.5 * nm, y: c.y), 1 - exp(-1), accuracy: 1e-9, "haze is 1 - 1/e at the haze distance")
        var hazeOnly = fade
        hazeOnly.ringStartM = 1e30
        hazeOnly.ringEndM = 2e30
        XCTAssertEqual(hazeOnly.amount(x: c.x + 500 * nm, y: c.y), Flight3DLimits.hazeMax, "haze alone never hides: capped at 0.85")
        XCTAssertEqual(hazeOnly.ringAmount(x: c.x + 500 * nm, y: c.y), 0)
        XCTAssertEqual(fade.amount(x: .nan, y: 0), 1, "a point that is not a number fades out")
        XCTAssertEqual(fade.ringAmount(x: 0, y: .infinity), 1)

        // A ribbon cannot be faded by the shader (its vertices are no longer world positions), so each end
        // carries the fade of its own world point: rgb toward the haze colour, alpha thinned by the ring.
        let amber = Flight3DColor(r: 1, g: 0.58, b: 0, a: 0.8)
        let near = F3Vec3(x: 2_000, y: 20 * nm, z: 500), far = F3Vec3(x: 2_000, y: 50 * nm, z: 500)
        let deep = F3Vec3(x: 2_000, y: 53 * nm, z: 500)
        var w = writer(wide)
        var raw: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(append(&w, near, far, color: amber, applyFade: true, &raw, &indices))
        XCTAssertTrue(append(&w, near, far, color: amber, applyFade: false, &raw, &indices))
        XCTAssertTrue(append(&w, far, deep, color: amber, applyFade: true, &raw, &indices))
        let all = ribbons(raw)
        XCTAssertEqual(all.count, 3)
        for (ribbon, end, p) in [(0, 0, near), (0, 1, far), (2, 0, far), (2, 1, deep)] {
            let shader = shaderFade(sceneFade, x: Float(p.x), y: Float(p.y))
            let mix = min(max(shader.haze, shader.ring), Float(sceneFade.hazeMax))
            let core = all[ribbon][end * 4 + 1].color
            XCTAssertEqual(core.r, amber.r + (haze.r - amber.r) * mix, accuracy: 1e-4, "\(p.y / nm) NM: mixed toward the haze colour")
            XCTAssertEqual(core.g, amber.g + (haze.g - amber.g) * mix, accuracy: 1e-4)
            XCTAssertEqual(core.b, amber.b + (haze.b - amber.b) * mix, accuracy: 1e-4)
            XCTAssertEqual(core.a, amber.a * (1 - shader.ring), accuracy: 1e-4, "\(p.y / nm) NM: alpha thinned by the ring only")
            XCTAssertEqual(all[ribbon][end * 4].color.a, 0, "the feather's outside stays clear")
            XCTAssertEqual(all[ribbon][end * 4 + 2].color, core, "both core edges of an end are one colour")
        }
        for v in [1, 2, 5, 6] {
            XCTAssertEqual(all[1][v].color, amber, "without the fade the colour is written as given")
        }
        // Deep in the ring the terrain is nearly all sky colour. The line follows it there, up to the haze cap,
        // so that its last faint stretch is not a saturated streak over washed-out ground.
        let deepShader = shaderFade(sceneFade, x: Float(deep.x), y: Float(deep.y))
        XCTAssertGreaterThan(deepShader.ring, deepShader.haze, "at 53 NM the ring term is the larger")
        XCTAssertEqual(all[2][5].color.r, amber.r + (haze.r - amber.r) * Float(Flight3DLimits.hazeMax), accuracy: 1e-4)
        XCTAssertEqual(all[0][1].color.a, amber.a, "inside the ring start alpha is untouched")
        XCTAssertLessThan(all[0][5].color.a, amber.a * 0.6, "in the ring the line thins out with the terrain")
        XCTAssertGreaterThan(all[0][5].color.b, all[0][1].color.b, "and is nearer the haze colour than its near end")
    }

    // MARK: Labels

    private typealias Candidate = Flight3DLabelLayout.Candidate

    private let page = Flight3DViewport(widthPt: 400, heightPt: 300, scale: 2, topInsetPt: 0, bottomInsetPt: 0)

    private func candidate(_ id: String, _ text: String? = nil, _ kind: Flight3DLabelKind = .traffic, x: Double, y: Double) -> Candidate {
        Candidate(id: id, text: text ?? id, kind: kind, anchorXPt: x, anchorYPt: y)
    }

    private func place(_ candidates: [Candidate], previous: [Flight3DLabel] = [], in viewport: Flight3DViewport? = nil,
                       speed: Double = 0) -> [Flight3DLabel] {
        var out = [Flight3DLabel(id: "stale", text: "left over from the frame before", kind: .rangeRing, xPt: 1, yPt: 1, slot: 0)]
        Flight3DLabelLayout.place(candidates, previous: previous, viewport: viewport ?? page, screenSpeedPtPerS: speed, into: &out)
        return out
    }

    /// The box the screen draws for a label, in whole points: the same arithmetic as the label canvas.
    private func box(_ label: Flight3DLabel) -> (minX: Int, minY: Int, maxX: Int, maxY: Int) {
        let width = Int((Double(label.text.count) * Flight3DLimits.labelCharWidthPt).rounded(.up) + Flight3DLimits.labelBoxPadPt)
        return (label.xPt, label.yPt, label.xPt + width, label.yPt + Int(Flight3DLimits.labelLineHeightPt))
    }

    private func overlap(_ a: Flight3DLabel, _ b: Flight3DLabel) -> Bool {
        let p = box(a), q = box(b)
        return p.minX < q.maxX && q.minX < p.maxX && p.minY < q.maxY && q.minY < p.maxY
    }

    func testSlotHysteresisKeepsSlotWhileFree() {
        let text = "N123AB +05"                       // ten characters: a box 82 pt wide
        XCTAssertEqual(box(Flight3DLabel(id: "", text: text, kind: .traffic, xPt: 0, yPt: 0, slot: 0)).maxX, 82)

        // Near the right edge there is no room on the right: the label goes left.
        let first = place([candidate("a", text, x: 350, y: 150)])
        XCTAssertEqual(first.map(\.slot), [1])
        XCTAssertEqual(first.first?.xPt, 350 - 10 - 82)

        // The anchor has moved in and the right is free now. A fresh label takes it; this one stays left.
        let moved = [candidate("a", text, x: 300, y: 150)]
        XCTAssertEqual(place(moved).map(\.slot), [0], "with no history the first free slot is the right")
        let second = place(moved, previous: first)
        XCTAssertEqual(second.map(\.slot), [1], "a label keeps its side while that side is free")
        XCTAssertEqual(second.first?.xPt, 300 - 10 - 82)

        // Something more important now sits on the left: the kept slot is not free, so the label moves...
        let blocker = candidate("own", "No GPS altitude", .ownshipState, x: 180, y: 150)
        let third = place(moved + [blocker], previous: second)
        XCTAssertEqual(third.map(\.id), ["own", "a"])
        XCTAssertEqual(third.map(\.slot), [0, 0], "the ownship tag is placed first and covers the left slot")
        XCTAssertFalse(overlap(third[0], third[1]))
        // ...and does not move back when the left frees up again.
        XCTAssertEqual(place(moved, previous: third).map(\.slot), [0], "hysteresis holds the new side too")

        // History under another id, or with a slot that does not exist, is no history.
        XCTAssertEqual(place(moved, previous: [Flight3DLabel(id: "b", text: text, kind: .traffic, xPt: 0, yPt: 0, slot: 1)]).map(\.slot), [0])
        XCTAssertEqual(place(moved, previous: [Flight3DLabel(id: "a", text: text, kind: .traffic, xPt: 0, yPt: 0, slot: 9)]).map(\.slot), [0])
        // Above and below are remembered like left and right.
        XCTAssertEqual(place(moved, previous: [Flight3DLabel(id: "a", text: text, kind: .traffic, xPt: 0, yPt: 0, slot: 3)]).map(\.slot), [3])
    }

    func testWholePointPositions() throws {
        // "ABC": ceil(3 x 7.4) + 8 = 31 pt wide, 15 pt high, gap 10 pt.
        let right = try XCTUnwrap(place([candidate("r", "ABC", x: 100.3, y: 200.6)]).first)
        XCTAssertEqual(right.slot, 0)
        XCTAssertEqual(right.xPt, 110, "right: anchor + gap = 110.3")
        XCTAssertEqual(right.yPt, 193, "centred on the anchor: 200.6 - 7.5 = 193.1")
        let keep = { (slot: Int) in [Flight3DLabel(id: "r", text: "ABC", kind: .traffic, xPt: 0, yPt: 0, slot: slot)] }
        let left = try XCTUnwrap(place([candidate("r", "ABC", x: 100.3, y: 200.6)], previous: keep(1)).first)
        XCTAssertEqual([left.slot, left.xPt, left.yPt], [1, 59, 193], "left: 100.3 - 10 - 31 = 59.3")
        let above = try XCTUnwrap(place([candidate("r", "ABC", x: 100.3, y: 200.6)], previous: keep(2)).first)
        XCTAssertEqual([above.slot, above.xPt, above.yPt], [2, 85, 176], "above: 100.3 - 15.5 = 84.8, 200.6 - 10 - 15 = 175.6")
        let below = try XCTUnwrap(place([candidate("r", "ABC", x: 100.3, y: 200.6)], previous: keep(3)).first)
        XCTAssertEqual([below.slot, below.xPt, below.yPt], [3, 85, 211], "below: 200.6 + 10 = 210.6")

        // A label that has not moved a whole point is the same label: nothing to publish.
        var published = 0
        var last: [Flight3DLabel] = []
        for step in 0 ..< 50 {
            let now = place([candidate("r", "ABC", x: 100 + Double(step) * 0.1, y: 200)], previous: last)
            if now != last { published += 1 }
            last = now
        }
        XCTAssertEqual(published, 6, "five points of travel in fifty frames: the first placement and five moves")

        // Counted in characters, as the screen counts: an arrow is one, whatever it is in bytes.
        let arrow = try XCTUnwrap(place([candidate("t", "N1 +05 ↑", x: 200, y: 100)], previous: [
            Flight3DLabel(id: "t", text: "", kind: .traffic, xPt: 0, yPt: 0, slot: 1)]).first)
        XCTAssertEqual(arrow.xPt, 200 - 10 - (Int((8 * 7.4).rounded(.up)) + 8), "eight characters wide")
    }

    func testPriorityOrderAndCap() {
        let big = Flight3DViewport(widthPt: 2_000, heightPt: 2_000, scale: 1, topInsetPt: 0, bottomInsetPt: 0)
        let kinds: [Flight3DLabelKind] = [.rangeRing, .airspace, .airspaceSafety, .trafficOld, .traffic, .ownEcho, .ownshipState]
        // Forty labels on a grid with room for all of them, offered least important first.
        var candidates: [Candidate] = []
        for n in 0 ..< 40 {
            candidates.append(candidate("c\(n)", "LABEL \(n)", kinds[n % kinds.count], x: 100 + Double(n % 8) * 220, y: 100 + Double(n / 8) * 60))
        }
        let out = place(candidates, in: big)
        XCTAssertEqual(out.count, Flight3DLimits.maxLabels, "28 at most")
        XCTAssertEqual(Flight3DLimits.maxLabels, 28)

        var expected: [Candidate] = []
        for kind in kinds.reversed() {
            expected.append(contentsOf: candidates.filter { $0.kind == kind })
        }
        XCTAssertEqual(out.map(\.id), expected.prefix(Flight3DLimits.maxLabels).map(\.id),
                       "most important kind first, input order within a kind; what is cut is the least important")
        XCTAssertEqual(out.map(\.kind.rawValue), out.map(\.kind.rawValue).sorted())
        XCTAssertFalse(out.contains { $0.kind == .rangeRing }, "the range rings are the first to go")
        XCTAssertTrue(out.allSatisfy { $0.slot == 0 }, "with room for all, every label is on the right")

        // Priority also decides who gets a contested place: the later, more important candidate wins it.
        let contested = place([candidate("ring", "10 NM", .rangeRing, x: 370, y: 150), candidate("tfr", "TFR 1/2345", .airspaceSafety, x: 370, y: 150)])
        XCTAssertEqual(contested.map(\.id), ["tfr", "ring"])
        XCTAssertEqual(contested.map(\.slot), [1, 2], "the TFR takes the one side with room; the ring label goes above")

        XCTAssertTrue(place([]).isEmpty, "no candidates: the list is emptied, not left as it was")
        var reused: [Flight3DLabel] = []
        reused.reserveCapacity(Flight3DLimits.maxLabels)
        let capacity = reused.capacity
        for _ in 0 ..< 3 {
            Flight3DLabelLayout.place(candidates, previous: [], viewport: big, screenSpeedPtPerS: 0, into: &reused)
        }
        XCTAssertEqual(reused.capacity, capacity, "the caller's array is refilled in place, frame after frame")
        XCTAssertEqual(reused, out)
    }

    func testNonCriticalHiddenDuringFastMotionCriticalKept() {
        let kinds: [Flight3DLabelKind] = [.ownshipState, .ownEcho, .traffic, .trafficOld, .airspaceSafety, .airspace, .rangeRing]
        let candidates = kinds.enumerated().map { candidate("k\($0.offset)", "KIND \($0.offset)", $0.element, x: 60, y: 20 + Double($0.offset) * 40) }
        let limit = Flight3DLimits.labelHideAboveSpeedPtPerS
        XCTAssertEqual(place(candidates, speed: 0).map(\.kind), kinds, "at rest every kind is shown")
        XCTAssertEqual(place(candidates, speed: limit).map(\.kind), kinds, "at the limit itself nothing hides")
        let fast = place(candidates, speed: limit + 0.1)
        XCTAssertEqual(fast.map(\.kind), [.ownshipState, .ownEcho, .traffic, .trafficOld, .airspaceSafety],
                       "while the camera swings, names go and what a symbol IS stays")
        XCTAssertTrue(fast.allSatisfy(\.kind.isCritical))
        XCTAssertEqual(limit, 250)

        // A hidden label does not hold a place: a critical one behind it in the list gets the right-hand slot.
        let behind = place([candidate("area", "MOA", .airspace, x: 200, y: 150), candidate("n1", "N1 +02", .traffic, x: 200, y: 150)],
                           speed: limit + 1)
        XCTAssertEqual(behind.map(\.id), ["n1"])
        XCTAssertEqual(behind.first?.slot, 0)
    }

    func testInsetsRespected() {
        let chrome = Flight3DViewport(widthPt: 400, heightPt: 600, scale: 2, topInsetPt: 100, bottomInsetPt: 150)
        let bandTop = 100, bandBottom = 450
        let candidates = [
            candidate("under-top", x: 200, y: 50), candidate("under-bottom", x: 200, y: 500),
            candidate("off-left", x: -5, y: 300), candidate("off-right", x: 405, y: 300),
            candidate("top-edge", x: 100, y: 104), candidate("bottom-edge", x: 300, y: 446),
            candidate("middle", x: 200, y: 300),
        ]
        let out = place(candidates, in: chrome)
        XCTAssertEqual(out.map(\.id), ["top-edge", "bottom-edge", "middle"],
                       "a label whose anchor is under the chrome or off the view names something that cannot be seen")
        XCTAssertEqual(out.map(\.slot), [3, 2, 0], "just under the top chrome only 'below' fits; just over the bottom bars only 'above'")
        for label in out {
            let b = box(label)
            XCTAssertTrue(b.minX >= 0 && b.maxX <= 400, "\(label.id) is inside the view")
            XCTAssertTrue(b.minY >= bandTop && b.maxY <= bandBottom, "\(label.id) is clear of both insets")
        }

        // An anchor with no slot wholly in the band is dropped, not pushed under the chrome.
        let thin = Flight3DViewport(widthPt: 400, heightPt: 300, scale: 2, topInsetPt: 140, bottomInsetPt: 146)
        XCTAssertTrue(place([candidate("squeezed", x: 200, y: 147)], in: thin).isEmpty, "a 14 pt band holds no 15 pt box")
        let covered = Flight3DViewport(widthPt: 400, heightPt: 300, scale: 2, topInsetPt: 200, bottomInsetPt: 150)
        XCTAssertTrue(place([candidate("none", x: 200, y: 150)], in: covered).isEmpty, "chrome over the whole view: no labels")
        let unsized = Flight3DViewport(widthPt: 0, heightPt: 0, scale: 2, topInsetPt: 0, bottomInsetPt: 0)
        XCTAssertTrue(place([candidate("none", x: 0, y: 0)], in: unsized).isEmpty, "a view with no size yet: no labels")
        XCTAssertTrue(place([candidate("nan", x: .nan, y: 150), candidate("empty", "", x: 200, y: 150)]).isEmpty,
                      "an anchor that is not a number, or nothing to say, is no label")
    }

    func testNoOverlap() {
        var rng = Lcg(state: 7)
        let kinds: [Flight3DLabelKind] = [.traffic, .trafficOld, .airspaceSafety, .airspace, .rangeRing, .ownEcho]
        var previous: [Flight3DLabel] = []
        var most = 0
        for frame in 0 ..< 40 {
            // Sixty labels crowded into the middle of the view, drifting a little each frame.
            var candidates: [Candidate] = []
            for n in 0 ..< 60 {
                let text = String(repeating: "W", count: 2 + Int(rng.next() * 14))
                candidates.append(candidate("c\(n)", text, kinds[n % kinds.count], x: rng.next(in: 60 ... 340) + Double(frame), y: rng.next(in: 40 ... 260)))
            }
            let out = place(candidates, previous: previous)
            XCTAssertLessThanOrEqual(out.count, Flight3DLimits.maxLabels)
            XCTAssertEqual(Set(out.map(\.id)).count, out.count, "a candidate is placed once")
            for (i, a) in out.enumerated() {
                let b = box(a)
                XCTAssertTrue(b.minX >= 0 && b.maxX <= 400 && b.minY >= 0 && b.maxY <= 300, "frame \(frame): \(a.id) is inside the view")
                XCTAssertTrue(a.slot >= 0 && a.slot < Flight3DLimits.labelSlotCount)
                for other in out[(i + 1)...] {
                    XCTAssertFalse(overlap(a, other), "frame \(frame): \(a.id) and \(other.id) overlap")
                }
            }
            XCTAssertEqual(place(candidates, previous: previous), out, "the same inputs give the same layout")
            most = max(most, out.count)
            previous = out
        }
        XCTAssertGreaterThan(most, 8, "the crowd is dense enough to contest places, and still most of a frame's cap is placed")

        // Five labels on one anchor: four slots, four labels, the fifth has nowhere to go.
        let stack = place((0 ..< 5).map { candidate("s\($0)", "SAME", x: 200, y: 150) })
        XCTAssertEqual(stack.map(\.id), ["s0", "s1", "s2", "s3"])
        XCTAssertEqual(stack.map(\.slot), [0, 1, 2, 3], "right, left, above, below")
        // Boxes that only touch do not overlap: a label directly below another's box is allowed.
        let touching = place([candidate("upper", "AB", x: 100, y: 100), candidate("lower", "AB", x: 100, y: 115)])
        XCTAssertEqual(touching.map(\.slot), [0, 0])
        XCTAssertEqual(box(touching[0]).maxY, box(touching[1]).minY)
    }

    // MARK: Release-only: the guards behind the asserts

    #if !DEBUG
    /// In a debug build each of these stops at its assert. In a release build the guard beside it must
    /// answer the documented fallback: nothing drawn, nothing counted, no trap.
    func testReleaseFallbacksNeverTrap() {
        let a = F3Vec3(x: -200, y: 5_000, z: 900), b = F3Vec3(x: 300, y: 5_000, z: 1_100)
        var w = writer(wide)
        var raw: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(append(&w, F3Vec3(x: .nan, y: 5_000, z: 900), b, &raw, &indices))
        XCTAssertTrue(append(&w, a, F3Vec3(x: 0, y: .infinity, z: 0), &raw, &indices))
        XCTAssertTrue(append(&w, a, b, widthPt: 0, &raw, &indices))
        XCTAssertTrue(append(&w, a, b, widthPt: -.infinity, &raw, &indices))
        XCTAssertTrue(w.appendDashed(a, b, dashM: 0, widthPt: 2, color: white, applyFade: false, vertices: &raw, indices: &indices))
        XCTAssertTrue(w.appendDashed(a, b, dashM: .nan, widthPt: 2, color: white, applyFade: false, vertices: &raw, indices: &indices))
        XCTAssertTrue(w.appendDashed(a, b, dashM: 400, phaseM: .infinity, widthPt: 2, color: white, applyFade: false,
                                     vertices: &raw, indices: &indices))
        XCTAssertTrue(raw.isEmpty && indices.isEmpty, "a line that makes no sense draws nothing")
        XCTAssertEqual(w.written + w.dropped, 0, "and is not reported as a dropped line")

        var ragged = [Float](repeating: 0, count: 5)
        XCTAssertFalse(append(&w, a, b, &ragged, &indices), "an array that does not hold whole vertices is not written into")
        XCTAssertEqual(ragged.count, 5)
        XCTAssertEqual(w.dropped, 1)

        var unscaled = Flight3DRibbonWriter(viewProjection: matrix(wide),
                                            viewport: Flight3DViewport(widthPt: 800, heightPt: 600, scale: .nan, topInsetPt: 0, bottomInsetPt: 0),
                                            fade: sceneFade, hazeColor: haze)
        XCTAssertTrue(append(&unscaled, a, b, &raw, &indices))
        XCTAssertTrue(vertices(raw).allSatisfy { $0.x.isFinite && $0.y.isFinite }, "a scale that is not a number is taken as 1")

        var broken = Flight3DRibbonWriter(viewProjection: F3Mat4(c0r0: .nan, c0r1: 0, c0r2: 0, c0r3: 0, c1r0: 0, c1r1: 1, c1r2: 0, c1r3: 0,
                                                                 c2r0: 0, c2r1: 0, c2r2: 1, c2r3: 0, c3r0: 0, c3r1: 0, c3r2: 0, c3r3: 1),
                                          viewport: wide, fade: sceneFade, hazeColor: haze)
        var none: [Float] = []
        XCTAssertTrue(append(&broken, F3Vec3(x: 0.1, y: 0.1, z: 0.5), F3Vec3(x: 0.4, y: 0.2, z: 0.5), &none, &indices))
        XCTAssertTrue(none.isEmpty, "a matrix that is not a number puts no NaN in a vertex")
    }
    #endif
}
