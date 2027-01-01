import XCTest
@testable import ATCTranscribe

/// The conventions of the picture instrument, each pinned on a frame small enough to work out by hand.
///
/// Every picture test reads its pixels through `Flight3DSoftRaster`. A convention the rasteriser has wrong is
/// therefore wrong in all of them at once, and in the same direction as the assertion that should have caught
/// it: a mirrored picture, a wall culled the other way or a blend in the other order would still pass. So
/// nothing here is composed by the engine. Each frame is a few triangles whose right answer is known without
/// the code under test, the numbers in the comments are worked from the shader text, and the expected colours
/// are written out here, not computed by the rasteriser's own functions.
///
/// Most frames are 64 x 64 pixels with vertices on whole or half pixels, so that edges, centres and depths
/// are exact in Float and an assertion can ask for equality.
final class Flight3DSoftRasterTests: XCTestCase {

    private typealias Uniforms = Flight3DSoftRaster.Uniforms
    private typealias RGB = (r: Double, g: Double, b: Double)

    private static let black = Flight3DColor(r: 0, g: 0, b: 0, a: 1)
    private static let white = Flight3DColor(r: 1, g: 1, b: 1, a: 1)
    private static let red = Flight3DColor(r: 1, g: 0, b: 0, a: 1)
    private static let green = Flight3DColor(r: 0, g: 1, b: 0, a: 1)
    private static let blue = Flight3DColor(r: 0, g: 0, b: 1, a: 1)

    // MARK: - Hand-made frames

    /// One corner of a hand-made triangle, in the layout of a vertex.
    private struct Corner {
        var x: Float
        var y: Float
        var z: Float
        var color: Flight3DColor
        var aux: Float
    }

    /// A frame under construction. Every `draw` adds its own vertices and one batch, in call order.
    private struct Picture {
        var frame = Flight3DFrame()
        var terrain = Flight3DMesh.empty
        var airspace = Flight3DMesh.empty

        init(widthPx: Int = 64, heightPx: Int = 64, clear: Flight3DColor = Flight3DColor(r: 0, g: 0, b: 0, a: 1),
             world: Uniforms = Uniforms(), clip: Uniforms = Uniforms()) {
            frame.widthPx = widthPx
            frame.heightPx = heightPx
            frame.clearColor = clear
            world.write(into: &frame.uniforms, block: 0)
            clip.write(into: &frame.uniforms, block: 1)
        }

        /// Three corners per triangle. The defaults are the plainest batch there is: clip space, opaque,
        /// no depth, no culling.
        mutating func draw(_ corners: [Corner], kind: Flight3DBatchKind = .ribbonsOnTop, source: Flight3DMeshSource = .dynamic,
                           shader: Flight3DShader = .solid, blend: Flight3DBlend = .opaque, depthTest: Bool = false,
                           depthWrite: Bool = false, cull: Flight3DCull = .none, space: Flight3DSpace = .clip) {
            var mesh: Flight3DMesh
            switch source {
            case .terrain: mesh = terrain
            case .airspace: mesh = airspace
            case .dynamic: mesh = Flight3DMesh(vertices: frame.dynamicVertices, indices: frame.dynamicIndices)
            }
            let indexStart = mesh.indices.count
            for corner in corners {
                mesh.indices.append(UInt32(mesh.vertexCount))
                mesh.vertices += [corner.x, corner.y, corner.z, corner.color.r, corner.color.g, corner.color.b,
                                  corner.color.a, corner.aux]
            }
            switch source {
            case .terrain: terrain = mesh
            case .airspace: airspace = mesh
            case .dynamic:
                frame.dynamicVertices = mesh.vertices
                frame.dynamicIndices = mesh.indices
            }
            frame.batches.append(Flight3DBatch(kind: kind, source: source, shader: shader, blend: blend, depthTest: depthTest,
                                               depthWrite: depthWrite, cull: cull, space: space, indexStart: indexStart,
                                               indexCount: corners.count))
        }

        var raster: Flight3DSoftRaster { Flight3DSoftRaster(frame: frame, terrain: terrain, airspace: airspace) }
    }

    private static func corner(_ x: Double, _ y: Double, _ z: Double, _ color: Flight3DColor, aux: Double = 0) -> Corner {
        Corner(x: Float(x), y: Float(y), z: Float(z), color: color, aux: Float(aux))
    }

    /// Two triangles over a rectangle at one depth, both counter-clockwise with +y up.
    private static func rect(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, z: Double = 0.5,
                             _ color: Flight3DColor, aux: Double = 0) -> [Corner] {
        let bottomLeft = corner(x0, y0, z, color, aux: aux), bottomRight = corner(x1, y0, z, color, aux: aux)
        let topRight = corner(x1, y1, z, color, aux: aux), topLeft = corner(x0, y1, z, color, aux: aux)
        return [bottomLeft, bottomRight, topRight, bottomLeft, topRight, topLeft]
    }

    /// `rect` in NDC from the pixel edges it should have on the 64 x 64 frame: left, top, right, bottom.
    private static func pixelRect(_ left: Double, _ top: Double, _ right: Double, _ bottom: Double, z: Double = 0.5,
                                  _ color: Flight3DColor, aux: Double = 0) -> [Corner] {
        rect(left / 32 - 1, 1 - bottom / 32, right / 32 - 1, 1 - top / 32, z: z, color, aux: aux)
    }

    /// Block 0 for a map seen from straight above on the 64 x 64 frame: 10 m a pixel, east to the right,
    /// north up, the origin in the middle, higher ground nearer the eye. Pixel (i, j) is centred on
    /// x = 10 (i - 31.5), y = 10 (31.5 - j). Contours every 152.4 m are set up but not yet inked.
    private static func mapUniforms() -> Uniforms {
        var u = Uniforms()
        u.viewProjection.c0r0 = 1.0 / 320
        u.viewProjection.c1r1 = 1.0 / 320
        u.viewProjection.c2r2 = -1.0 / 10_000
        u.viewProjection.c3r2 = 0.5
        u.contourIntervalM = 152.4
        u.contourGateLo = 1.0e-5
        u.lineHalfWidthPx = 0.6
        return u
    }

    /// Ground from x0 to x1 (and 400 m north and south) whose height is linear in x and y, so that its two
    /// triangles are one plane and every pixel has the same slope.
    private static func ground(_ heightM: (Double, Double) -> Double, _ color: Flight3DColor, aux: Double = 0,
                               x0: Double = -400, x1: Double = 400) -> [Corner] {
        let southWest = corner(x0, -400, heightM(x0, -400), color, aux: aux)
        let southEast = corner(x1, -400, heightM(x1, -400), color, aux: aux)
        let northEast = corner(x1, 400, heightM(x1, 400), color, aux: aux)
        let northWest = corner(x0, 400, heightM(x0, 400), color, aux: aux)
        return [southWest, southEast, northEast, southWest, northEast, northWest]
    }

    /// An eye looking north (true azimuth 0) through a square 60 degree lens, near 1 m, far 1,000 m.
    private static func camera(eye: F3Vec3, pitchDownDeg: Double = 0) -> F3Mat4 {
        Flight3DProjection.perspective(fovYDeg: 60, aspect: 1, nearM: 1, farM: 1_000)
            * Flight3DProjection.view(eye: eye, yawDeg: 0, pitchDownDeg: pitchDownDeg)
    }

    private static func rgb(_ c: Flight3DColor) -> RGB { (Double(c.r), Double(c.g), Double(c.b)) }

    private static func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
        (a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t)
    }

    private static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = min(max((x - e0) / (e1 - e0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    private func assertColor(_ got: Flight3DColor, _ want: RGB, accuracy: Double = 1.0e-4, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Double(got.r), want.r, accuracy: accuracy, "red. " + message, file: file, line: line)
        XCTAssertEqual(Double(got.g), want.g, accuracy: accuracy, "green. " + message, file: file, line: line)
        XCTAssertEqual(Double(got.b), want.b, accuracy: accuracy, "blue. " + message, file: file, line: line)
    }

    // MARK: - Clip space

    func testNothingDrawnIsClearColourDepthOneAndFullTransmission() {
        let clear = Flight3DColor(r: 0.1, g: 0.2, b: 0.3, a: 1)
        let raster = Picture(clear: clear).raster
        let sample = raster.sample(atPx: (10, 20))
        XCTAssertEqual(sample.color, clear)
        XCTAssertEqual(sample.depth, 1, "depth clears to 1, the far plane")
        XCTAssertEqual(sample.transmission, 1)
        XCTAssertEqual(sample.fragmentCount, 0)
        XCTAssertFalse(sample.drew(.terrain))
        XCTAssertEqual(raster.color(atPx: (-1, 0)), clear, "a pixel outside the frame answers as an empty one")
        XCTAssertEqual(raster.color(atPx: (64, 0)), clear)
        XCTAssertEqual(raster.depth(atPx: (0, 64)), 1)
        XCTAssertEqual(raster.transmission(atPx: (0, -1)), 1)
    }

    func testNdcPlusYIsTheTopOfThePictureAndPixelsAreSampledAtTheirCentres() {
        var picture = Picture()
        picture.draw(Self.rect(0, 0, 1, 1, Self.red))
        let raster = picture.raster
        XCTAssertEqual(raster.color(atPx: (48, 16)), Self.red, "x > 0, y > 0 is the top-right quarter: +y is UP")
        XCTAssertEqual(raster.color(atPx: (16, 16)), Self.black)
        XCTAssertEqual(raster.color(atPx: (48, 48)), Self.black, "row 48 is below the middle, where y < 0")
        XCTAssertEqual(raster.color(atPx: (16, 48)), Self.black)
        XCTAssertEqual(raster.color(atPx: (32, 31)), Self.red, "NDC 0 is the edge between pixels 31 and 32")
        XCTAssertEqual(raster.color(atPx: (31, 31)), Self.black)
        XCTAssertEqual(raster.color(atPx: (32, 32)), Self.black)
        XCTAssertEqual(raster.color(atPx: (63, 0)), Self.red, "pixel (0, 0) is the top-left corner, so (63, 0) is top-right")
        XCTAssertEqual(raster.color(atPx: (0, 63)), Self.black)
    }

    func testClipDepthRunsFromZeroAtNearToOneAtFar() {
        var picture = Picture()
        picture.draw(Self.pixelRect(0, 0, 16, 32, z: 0, Self.red))
        picture.draw(Self.pixelRect(16, 0, 32, 32, z: 1, Self.green))
        picture.draw(Self.pixelRect(32, 0, 48, 32, z: -0.01, Self.blue))
        picture.draw(Self.pixelRect(48, 0, 64, 32, z: 1.01, Self.white))
        picture.draw(Self.pixelRect(0, 32, 64, 64, z: 0.25, Self.white), depthTest: true, depthWrite: true)
        let raster = picture.raster
        XCTAssertEqual(raster.color(atPx: (8, 16)), Self.red, "depth 0 is ON the near plane and is drawn")
        XCTAssertEqual(raster.color(atPx: (24, 16)), Self.green, "depth 1 is ON the far plane and is drawn")
        XCTAssertEqual(raster.color(atPx: (40, 16)), Self.black, "in front of the near plane: not drawn")
        XCTAssertEqual(raster.color(atPx: (56, 16)), Self.black, "beyond the far plane: not drawn")
        XCTAssertEqual(raster.depth(atPx: (20, 48)), 0.25, "the depth attachment holds NDC z as it is")
    }

    func testNearPlaneCutsATriangleInClipSpaceAndFarPlaneDropsFragments() {
        var picture = Picture()
        // Depth is 0.5 x across the upper half, so only x >= 0 is in front of the near plane.
        let left = Self.corner(-1, 0, -0.5, Self.red), right = Self.corner(1, 0, 0.5, Self.red)
        picture.draw([left, right, Self.corner(1, 1, 0.5, Self.red), left, Self.corner(1, 1, 0.5, Self.red),
                      Self.corner(-1, 1, -0.5, Self.red)], depthTest: true, depthWrite: true)
        // Depth is 1 + 0.5 x across the lower half, so only x <= 0 is inside the far plane.
        let farLeft = Self.corner(-1, -1, 0.5, Self.green), farRight = Self.corner(1, -1, 1.5, Self.green)
        picture.draw([farLeft, farRight, Self.corner(1, 0, 1.5, Self.green), farLeft, Self.corner(1, 0, 1.5, Self.green),
                      Self.corner(-1, 0, 0.5, Self.green)], depthTest: true, depthWrite: true)
        let raster = picture.raster
        XCTAssertEqual(raster.color(atPx: (40, 16)), Self.red)
        XCTAssertEqual(raster.depth(atPx: (40, 16)), 0.1328125, "pixel 40 is centred on x = 0.265625; depth is linear on screen")
        XCTAssertEqual(raster.color(atPx: (32, 16)), Self.red, "the cut runs along x = 0, the edge between pixels 31 and 32")
        XCTAssertEqual(raster.color(atPx: (31, 16)), Self.black, "what is in front of the near plane is cut away")
        XCTAssertEqual(raster.color(atPx: (8, 16)), Self.black)
        XCTAssertEqual(raster.color(atPx: (31, 48)), Self.green)
        XCTAssertEqual(raster.color(atPx: (32, 48)), Self.black, "a fragment beyond depth 1 is dropped")
        XCTAssertEqual(raster.depth(atPx: (32, 48)), 1)
    }

    // MARK: - Matrices and spaces

    func testMatrixIsReadColumnMajorFromItsBlock() {
        // Floats 12 and 13 are column 3, rows 0 and 1: a move of +0.5 in x and -0.25 in y.
        // Read row-major they would be the first two elements of the w row, and nothing would move.
        var picture = Picture()
        picture.frame.uniforms[12] = 0.5
        picture.frame.uniforms[13] = -0.25
        picture.draw(Self.rect(-0.25, -0.25, 0.25, 0.25, Self.red), space: .world)
        let raster = picture.raster
        XCTAssertEqual(raster.color(atPx: (48, 40)), Self.red, "the square is centred on NDC (0.5, -0.25)")
        XCTAssertEqual(raster.color(atPx: (32, 32)), Self.black, "and no longer covers the middle")
        XCTAssertEqual(raster.worldUniforms.viewProjection.c3r0, 0.5)
        XCTAssertEqual(raster.worldUniforms.viewProjection.c3r1, -0.25)

        var moved = Uniforms()
        moved.viewProjection.c3r0 = 0.5
        moved.viewProjection.c3r1 = -0.25
        var viaCore = Picture(world: moved)
        XCTAssertEqual(viaCore.frame.uniforms, picture.frame.uniforms, "F3Mat4.write puts the same floats in the same places")
        viaCore.draw(Self.rect(-0.25, -0.25, 0.25, 0.25, Self.red), space: .world)
        XCTAssertEqual(viaCore.raster.color(atPx: (48, 40)), Self.red)
    }

    func testWorldBatchesUseBlockZeroAndClipBatchesBlockOne() {
        var world = Uniforms()
        world.viewProjection.c3r0 = 0.5
        world.hazeDistanceM = 1
        world.hazeMax = 1
        world.hazeColor = Self.green
        var picture = Picture(world: world)
        let square = Self.rect(-0.25, -0.25, 0.25, 0.25, Self.red)
        picture.draw(square, space: .clip)
        picture.draw(square, space: .world)
        let raster = picture.raster
        XCTAssertEqual(raster.color(atPx: (32, 32)), Self.red, "a clip-space batch is not moved by block 0 and not hazed by it")
        // The world square is drawn at x + 0.5. Pixel 54 is centred on NDC 0.703125, which is world x = 0.203125
        // and world y = -0.015625: haze = 1 - exp(-(x^2 + y^2)) with a haze distance of 1.
        let haze = 1 - exp(-(0.203125 * 0.203125 + 0.015625 * 0.015625))
        assertColor(raster.color(atPx: (54, 32)), Self.mix(Self.rgb(Self.red), Self.rgb(Self.green), haze), accuracy: 1.0e-6,
                    "a world-space batch is moved and hazed by block 0, and its haze is measured in WORLD x, y")

        var clip = Uniforms()
        clip.viewProjection.c3r1 = 0.5
        var odd = Picture(clip: clip)
        odd.draw(square, space: .clip)
        XCTAssertEqual(odd.raster.color(atPx: (32, 16)), Self.red, "block 1 is read, not assumed: the renderer binds it as it is")
        XCTAssertEqual(odd.raster.color(atPx: (32, 32)), Self.black)
    }

    // MARK: - Faces

    func testCounterClockwiseInNdcIsTheFrontFaceAndCullDropsTheNamedFace() {
        let counterClockwise = [Self.corner(-0.9, -0.5, 0.5, Self.red), Self.corner(-0.1, -0.5, 0.5, Self.red),
                                Self.corner(-0.5, 0.5, 0.5, Self.red)]
        let clockwise = [Self.corner(0.1, -0.5, 0.5, Self.green), Self.corner(0.5, 0.5, 0.5, Self.green),
                         Self.corner(0.9, -0.5, 0.5, Self.green)]
        let expected: [(cull: Flight3DCull, left: Flight3DColor, right: Flight3DColor)] = [
            (.none, Self.red, Self.green), (.back, Self.red, Self.black), (.front, Self.black, Self.green)]
        for want in expected {
            var picture = Picture()
            picture.draw(counterClockwise + clockwise, cull: want.cull)
            let raster = picture.raster
            XCTAssertEqual(raster.color(atPx: (16, 36)), want.left, "the counter-clockwise triangle with cull \(want.cull)")
            XCTAssertEqual(raster.color(atPx: (48, 36)), want.right, "the clockwise triangle with cull \(want.cull)")
        }
    }

    func testFrontCullKeepsOnlyTheFarWallOfABoxSeenFromOutside() {
        var world = Uniforms()
        world.viewProjection = Self.camera(eye: F3Vec3(x: 0, y: 0, z: 0))
        let tint = Flight3DColor(r: 0.18, g: 0.44, b: 0.93, a: 0.10)
        // Both walls are wound counter-clockwise seen from OUTSIDE the box, as the airspace mesh winds them.
        func wall(y: Double, outsideIsTowardsTheEye: Bool) -> [Corner] {
            let a = Self.corner(-20, y, -20, tint), b = Self.corner(20, y, -20, tint)
            let c = Self.corner(20, y, 20, tint), d = Self.corner(-20, y, 20, tint)
            return outsideIsTowardsTheEye ? [a, b, c, a, c, d] : [b, a, d, b, d, c]
        }
        let walls = wall(y: 50, outsideIsTowardsTheEye: true) + wall(y: 80, outsideIsTowardsTheEye: false)
        let grey = Flight3DColor(r: 0.5, g: 0.5, b: 0.5, a: 1)
        func raster(_ cull: Flight3DCull) -> Flight3DSoftRaster {
            var picture = Picture(clear: grey, world: world)
            picture.draw(walls, kind: .airspaceVolume, source: .airspace, blend: .alpha, depthTest: true, cull: cull, space: .world)
            return picture.raster
        }
        // The near wall spans pixels 10 to 54 and the far wall 18 to 46, so pixel 12 sees the near wall only.
        let farOnly = raster(.front)
        XCTAssertEqual(farOnly.sample(atPx: (32, 32)).fragmentCount, 1, "one wall blended, not two")
        XCTAssertEqual(farOnly.sample(atPx: (12, 32)).fragmentCount, 0, "and it is the FAR one: the near wall is the front face")
        XCTAssertEqual(farOnly.transmission(atPx: (32, 32)), 0.9, accuracy: 1.0e-6)
        assertColor(farOnly.color(atPx: (32, 32)), (0.018 + 0.45, 0.044 + 0.45, 0.093 + 0.45), accuracy: 1.0e-6)
        XCTAssertEqual(raster(.back).sample(atPx: (12, 32)).fragmentCount, 1, "cull back keeps the near wall")
        XCTAssertEqual(raster(.back).sample(atPx: (32, 32)).fragmentCount, 1)
        XCTAssertEqual(raster(.none).transmission(atPx: (32, 32)), 0.81, accuracy: 1.0e-6, "both walls: 0.9 x 0.9")
    }

    func testEdgeThroughAPixelCentreBelongsToOneTriangle() {
        var picture = Picture()
        let half = Flight3DColor(r: 1, g: 1, b: 1, a: 0.5)
        // The edges of this square run through the centres of pixel columns and rows 16 and 40, and the
        // diagonal its two triangles share runs through the centre of every pixel with x + y = 56.
        picture.draw(Self.pixelRect(16.5, 16.5, 40.5, 40.5, half), blend: .alpha)
        // A second square that shares the first one's right edge.
        picture.draw(Self.pixelRect(40.5, 16.5, 56.5, 40.5, half), blend: .alpha)
        let raster = picture.raster
        for step in 0 ..< 23 {
            let pixel = (x: 17 + step, y: 39 - step)
            XCTAssertEqual(raster.sample(atPx: pixel).fragmentCount, 1, "the shared diagonal at \(pixel) is blended once")
        }
        XCTAssertEqual(raster.sample(atPx: (16, 20)).fragmentCount, 1, "a left edge owns the centres on it")
        XCTAssertEqual(raster.sample(atPx: (20, 16)).fragmentCount, 1, "and so does a top edge")
        XCTAssertEqual(raster.sample(atPx: (16, 16)).fragmentCount, 1)
        XCTAssertEqual(raster.sample(atPx: (20, 40)).fragmentCount, 0, "a bottom edge does not")
        XCTAssertEqual(raster.sample(atPx: (56, 20)).fragmentCount, 0, "nor a right edge")
        XCTAssertEqual(raster.sample(atPx: (40, 20)).fragmentCount, 1, "so two squares side by side never blend their seam twice")
        assertColor(raster.color(atPx: (40, 20)), (0.5, 0.5, 0.5), accuracy: 0)
    }

    // MARK: - Perspective

    func testNearPlaneClipKeepsWhatIsInFrontOfTheEyeWithPerspectiveCorrectVaryings() {
        var world = Uniforms()
        world.viewProjection = Self.camera(eye: F3Vec3(x: 0, y: 0, z: 0))
        var picture = Picture(world: world)
        // A strip of floor 10 m under the eye, from 100 m ahead (red) to 100 m BEHIND the eye (blue).
        picture.draw([Self.corner(-10, 100, -10, Self.red), Self.corner(10, 100, -10, Self.red), Self.corner(0, -100, -10, Self.blue)],
                     depthTest: true, depthWrite: true, space: .world)
        let raster = picture.raster
        // The ray through the centre of row 63 points tan(30 deg) x 0.984375 below the horizon and meets the
        // floor `ahead` metres in front of the eye. Blue's share there is its share ALONG THE FLOOR.
        let ahead = 10 / (0.984375 * tan(30 * Double.pi / 180))
        let blueShare = (100 - ahead) / 200
        XCTAssertEqual(ahead, 17.5955, accuracy: 1.0e-3)
        let sample = raster.sample(atPx: (32, 63))
        assertColor(sample.color, (1 - blueShare, 0, blueShare), "the varyings are divided by w, not blended on screen")
        XCTAssertEqual(Double(sample.depth), 1_000 * (ahead - 1) / (999 * ahead), accuracy: 1.0e-5,
                       "depth = far (d - near) / ((far - near) d): 0 at the near plane, 1 at the far plane")
        XCTAssertEqual(raster.sample(atPx: (32, 39)).fragmentCount, 1, "the far end of the strip is 5.5 pixels below the horizon")
        XCTAssertEqual(raster.sample(atPx: (32, 36)).fragmentCount, 0)
        // Without the clip, the corner behind the eye divides by a negative w and lands ABOVE the horizon,
        // and the triangle drawn is a sliver between rows 26 and 38 that misses the whole foreground.
        XCTAssertEqual(raster.sample(atPx: (32, 30)).fragmentCount, 0, "nothing is drawn where the unclipped corner would wrap to")
        XCTAssertEqual(raster.sample(atPx: (20, 63)).fragmentCount, 1, "the foreground is 5.9 m wide on each side at the bottom row")
    }

    func testProjectNamesThePixelAndDepthAVertexIsDrawnAt() throws {
        var world = Uniforms()
        let eye = F3Vec3(x: 0, y: -500, z: 300)
        let matrix = Flight3DProjection.perspective(fovYDeg: 50, aspect: 320.0 / 240.0, nearM: 5, farM: 20_000)
            * Flight3DProjection.view(eye: eye, yawDeg: 0, pitchDownDeg: 20)
        world.viewProjection = matrix
        var picture = Picture(widthPx: 320, heightPx: 240, world: world)
        let point = F3Vec3(x: 30, y: 400, z: 120)
        let magenta = Flight3DColor(r: 1, g: 0, b: 1, a: 1)
        picture.draw([Self.corner(point.x - 15, point.y, point.z - 15, magenta), Self.corner(point.x + 15, point.y, point.z - 15, magenta),
                      Self.corner(point.x, point.y, point.z + 24, magenta)], depthTest: true, depthWrite: true, space: .world)
        let raster = picture.raster
        let hit = try XCTUnwrap(raster.project(point))
        let sample = raster.sample(atPx: hit.px)
        XCTAssertEqual(sample.color, magenta, "a marker drawn around the point covers the pixel the point projects to")
        XCTAssertEqual(sample.depth, hit.depth, accuracy: 2.0e-5)

        // The labels are placed by the core's own mapping: both must name the same pixel.
        let viewport = Flight3DViewport(widthPt: 320, heightPt: 240, scale: 1, topInsetPt: 0, bottomInsetPt: 0)
        let onScreen = try XCTUnwrap(viewport.point(matrix.transform(point)))
        XCTAssertEqual(hit.px.x, Int(onScreen.xPt))
        XCTAssertEqual(hit.px.y, Int(onScreen.yPt))
        XCTAssertGreaterThan(hit.px.x, 160, "east of a north-looking eye is right of the middle")

        XCTAssertNil(raster.project(F3Vec3(x: 0, y: -1_000, z: 300)), "behind the eye")
        XCTAssertNil(raster.project(F3Vec3(x: 5_000, y: 400, z: 120)), "off the side of the frame")
        XCTAssertNil(raster.project(F3Vec3(x: 0, y: 40_000, z: -14_000)), "beyond the far plane")

        XCTAssertTrue(raster.passesDepthTest(F3Vec3(x: point.x, y: point.y - 100, z: point.z)), "in front of the marker")
        // The line of sight runs (30, 900, -180) from the eye to the point; a ninth of it further on:
        XCTAssertFalse(raster.passesDepthTest(F3Vec3(x: point.x + 30.0 / 9, y: point.y + 100, z: point.z - 20)),
                       "behind it, on the same line of sight")
        XCTAssertFalse(raster.passesDepthTest(F3Vec3(x: 0, y: -1_000, z: 300)), "a point that is not on the frame is not seen")
    }

    // MARK: - Depth

    func testDepthCompareIsLessOrEqual() {
        func top(second: Double) -> Flight3DColor {
            var picture = Picture()
            picture.draw(Self.pixelRect(0, 0, 64, 64, z: 0.5, Self.red), depthTest: true, depthWrite: true)
            picture.draw(Self.pixelRect(0, 0, 64, 64, z: second, Self.green), depthTest: true, depthWrite: true)
            return picture.raster.color(atPx: (32, 32))
        }
        XCTAssertEqual(top(second: 0.5), Self.green, "EQUAL depth passes: the later batch wins a tie")
        XCTAssertEqual(top(second: Double(Float(0.5).nextUp)), Self.red, "one Float step farther fails")
        XCTAssertEqual(top(second: 0.4), Self.green, "nearer passes")
        XCTAssertEqual(top(second: 0.9), Self.red)
    }

    func testDepthIsWrittenOnlyByABatchThatTestsAndWrites() {
        var picture = Picture()
        picture.draw(Self.pixelRect(0, 0, 32, 64, z: 0.3, Self.red), depthTest: true, depthWrite: false)
        picture.draw(Self.pixelRect(32, 0, 64, 64, z: 0.3, Self.red), depthTest: false, depthWrite: true)
        picture.draw(Self.pixelRect(0, 0, 64, 32, z: 0.6, Self.green), depthTest: true, depthWrite: true)
        picture.draw(Self.pixelRect(0, 0, 64, 16, z: 0.8, Self.blue), depthTest: false, depthWrite: false)
        let raster = picture.raster
        XCTAssertEqual(raster.color(atPx: (16, 24)), Self.green, "a tested batch that does not write leaves depth at 1")
        XCTAssertEqual(raster.color(atPx: (48, 24)), Self.green, "an untested batch never writes, whatever its write flag says")
        XCTAssertEqual(raster.depth(atPx: (16, 24)), 0.6)
        XCTAssertEqual(raster.depth(atPx: (16, 48)), 1)
        XCTAssertEqual(raster.depth(atPx: (48, 48)), 1)
        XCTAssertEqual(raster.color(atPx: (16, 8)), Self.blue, "an untested batch draws over nearer depth")
        XCTAssertEqual(raster.depth(atPx: (16, 8)), 0.6, "and leaves it as it was")
    }

    // MARK: - Blending and order

    func testAlphaBlendIsPremultipliedSourceOverAndStraightInTheVertex() {
        let clear = Flight3DColor(r: 0.2, g: 0.4, b: 0.6, a: 1)
        var picture = Picture(clear: clear)
        picture.draw(Self.pixelRect(0, 0, 64, 64, Flight3DColor(r: 1, g: 0.5, b: 0, a: 0.25)), blend: .alpha)
        picture.draw(Self.pixelRect(0, 0, 32, 64, Flight3DColor(r: 0, g: 1, b: 0, a: 0.5)), blend: .alpha)
        let raster = picture.raster
        // One layer: src x a + dst x (1 - a) = (0.25, 0.125, 0) + 0.75 x (0.2, 0.4, 0.6).
        assertColor(raster.color(atPx: (48, 32)), (0.4, 0.425, 0.45), accuracy: 1.0e-6)
        // The second over the first: (0, 0.5, 0) + 0.5 x (0.4, 0.425, 0.45).
        assertColor(raster.color(atPx: (16, 32)), (0.2, 0.7125, 0.225), accuracy: 1.0e-6)
        XCTAssertEqual(raster.color(atPx: (16, 32)).a, 1, accuracy: 1.0e-6, "alpha over an opaque clear colour stays 1")
        XCTAssertEqual(raster.transmission(atPx: (16, 32)), 1, "only airspace-volume batches count towards transmission")
    }

    func testBatchesAndTheirTrianglesAreDrawnInOrder() {
        let redHalf = Flight3DColor(r: 1, g: 0, b: 0, a: 0.5), greenHalf = Flight3DColor(r: 0, g: 1, b: 0, a: 0.5)
        var redFirst = Picture()
        redFirst.draw(Self.pixelRect(0, 0, 64, 64, redHalf), blend: .alpha)
        redFirst.draw(Self.pixelRect(0, 0, 64, 64, greenHalf), blend: .alpha)
        assertColor(redFirst.raster.color(atPx: (40, 20)), (0.25, 0.5, 0), accuracy: 1.0e-6, "the later batch is on top")

        var greenFirst = Picture()
        greenFirst.draw(Self.pixelRect(0, 0, 64, 64, greenHalf), blend: .alpha)
        greenFirst.draw(Self.pixelRect(0, 0, 64, 64, redHalf), blend: .alpha)
        assertColor(greenFirst.raster.color(atPx: (40, 20)), (0.5, 0.25, 0), accuracy: 1.0e-6)

        var oneBatch = Picture()
        oneBatch.draw(Self.pixelRect(0, 0, 64, 64, redHalf) + Self.pixelRect(0, 0, 64, 64, greenHalf), blend: .alpha)
        assertColor(oneBatch.raster.color(atPx: (40, 20)), (0.25, 0.5, 0), accuracy: 1.0e-6, "inside a batch, index order is draw order")
    }

    func testOpaqueSolidBatchWithPartialAlphaThinsOutAndDoesNotGoDark() {
        var picture = Picture(clear: Self.white)
        picture.draw(Self.pixelRect(0, 0, 64, 64, Flight3DColor(r: 1, g: 0.5, b: 0.25, a: 0.5)), blend: .opaque)
        let stored = picture.raster.color(atPx: (32, 32))
        // The solid fragment returns rgb x a and a. Both solid pipelines blend, so half of the white behind it
        // shows through; stored unblended it would be (0.5, 0.25, 0.125), a solid going black in the ring fade.
        assertColor(stored, (1.0, 0.75, 0.625), accuracy: 1.0e-6, "half the fragment over half the white behind it")
        XCTAssertEqual(stored.a, 1.0, accuracy: 1.0e-6)
    }

    func testOpaqueSolidBatchWithFullAlphaHidesWhatIsBehind() {
        var picture = Picture(clear: Self.white)
        picture.draw(Self.pixelRect(0, 0, 64, 64, Flight3DColor(r: 1, g: 0.5, b: 0.25, a: 1)), blend: .opaque)
        assertColor(picture.raster.color(atPx: (32, 32)), (1.0, 0.5, 0.25), accuracy: 1.0e-6, "alpha 1 stores the colour unchanged")
    }

    func testTransmissionIsTheProductOverAirspaceFragmentsThatPassTheDepthTest() {
        var picture = Picture()
        picture.draw(Self.pixelRect(0, 0, 32, 64, z: 0.5, Self.white), kind: .terrain, depthTest: true, depthWrite: true)
        picture.draw(Self.pixelRect(0, 0, 64, 64, z: 0.3, Flight3DColor(r: 0, g: 0, b: 1, a: 0.1)), kind: .airspaceVolume,
                     blend: .alpha, depthTest: true)
        picture.draw(Self.pixelRect(0, 0, 64, 64, z: 0.7, Flight3DColor(r: 1, g: 0, b: 0, a: 0.2)), kind: .airspaceVolume,
                     blend: .alpha, depthTest: true)
        picture.draw(Self.pixelRect(0, 0, 64, 64, z: 0.9, Flight3DColor(r: 0, g: 1, b: 0, a: 0.5)), kind: .ghosts, blend: .alpha)
        let raster = picture.raster
        let overGround = raster.sample(atPx: (16, 32)), overNothing = raster.sample(atPx: (48, 32))
        XCTAssertEqual(overGround.transmission, 0.9, accuracy: 1.0e-6, "the fill behind the ground fails the depth test and does not count")
        XCTAssertEqual(overNothing.transmission, 0.72, accuracy: 1.0e-6, "0.9 x 0.8; the ghost batch is not airspace")
        XCTAssertEqual(overGround.fragmentCount, 3)
        XCTAssertEqual(overNothing.fragmentCount, 3)
        XCTAssertTrue(overGround.drew(.terrain) && overGround.drew(.airspaceVolume) && overGround.drew(.ghosts))
        XCTAssertFalse(overNothing.drew(.terrain))
        XCTAssertFalse(overGround.drew(.ribbonsTested))
        // White, then blue at 0.1 over it, then green at 0.5 over that.
        assertColor(overGround.color, (0.45, 0.95, 0.5), accuracy: 1.0e-6)
        XCTAssertEqual(raster.transmission(atPx: (16, 32)), overGround.transmission)
    }

    // MARK: - The terrain formula

    func testAuxIsFlatAndComesFromTheFirstVertexOfTheTriangle() {
        var world = Uniforms()
        world.awareOn = 1
        world.cautionAtOrAboveM = 1.0e9
        world.warningAtOrAboveM = 100
        world.awareMix = 1
        world.warningColor = Self.red
        var picture = Picture(world: world)
        // Left: only the FIRST vertex is above the threshold. Right: every vertex but the first is.
        picture.draw([Self.corner(-1, -1, 0.5, Self.white, aux: 200), Self.corner(0, -1, 0.5, Self.white, aux: 0),
                      Self.corner(-1, 1, 0.5, Self.white, aux: 0)], kind: .terrain, shader: .terrain, space: .world)
        picture.draw([Self.corner(0, -1, 0.5, Self.white, aux: 0), Self.corner(1, -1, 0.5, Self.white, aux: 200),
                      Self.corner(0, 1, 0.5, Self.white, aux: 200)], kind: .terrain, shader: .terrain, space: .world)
        let raster = picture.raster
        XCTAssertEqual(raster.color(atPx: (2, 61)), Self.red, "next to the first vertex")
        XCTAssertEqual(raster.color(atPx: (28, 62)), Self.red, "next to the second, whose own value is 0: not interpolated")
        XCTAssertEqual(raster.color(atPx: (1, 4)), Self.red, "next to the third")
        XCTAssertEqual(raster.color(atPx: (60, 62)), Self.white, "the first vertex alone decides, here too")
        XCTAssertEqual(raster.color(atPx: (33, 4)), Self.white)

        // The first vertex is in front of the near plane and is cut away; what is left keeps ITS value.
        var cut = Picture(world: world)
        cut.draw([Self.corner(-1, 0, -0.5, Self.white, aux: 200), Self.corner(1, -1, 0.5, Self.white, aux: 0),
                  Self.corner(1, 1, 0.5, Self.white, aux: 0)], kind: .terrain, shader: .terrain, space: .world)
        XCTAssertEqual(cut.raster.color(atPx: (60, 32)), Self.red)
        XCTAssertEqual(cut.raster.color(atPx: (16, 32)), Self.black, "the part in front of the near plane is not drawn")
    }

    func testTerrainAwarenessWarningIsSolidAndCautionIsHatched() {
        var world = Uniforms()
        world.awareOn = 1
        world.cautionAtOrAboveM = 50
        world.warningAtOrAboveM = 100
        world.awareMix = 0.7
        world.hatchPeriodPx = 8
        world.hatchLow = 0.35
        world.cautionColor = Flight3DColor(r: 1, g: 0.75, b: 0.1, a: 1)
        world.warningColor = Flight3DColor(r: 0.9, g: 0.12, b: 0.1, a: 1)
        let tint = Flight3DColor(r: 0.4, g: 0.5, b: 0.3, a: 1)
        func raster(_ uniforms: Uniforms) -> Flight3DSoftRaster {
            var picture = Picture(world: uniforms)
            picture.draw(Self.pixelRect(0, 0, 64, 16, tint, aux: 150) + Self.pixelRect(0, 16, 64, 32, tint, aux: 75)
                         + Self.pixelRect(0, 32, 64, 40, tint, aux: 49.9) + Self.pixelRect(0, 40, 64, 48, tint, aux: 100)
                         + Self.pixelRect(0, 48, 64, 56, tint, aux: 50), kind: .terrain, shader: .terrain, space: .world)
            return picture.raster
        }
        let on = raster(world)
        // Warning: mix(tint, warning, 0.7), the same on every pixel.
        for pixel in [(8, 4), (9, 4), (10, 4), (8, 5), (9, 5), (10, 5), (8, 6), (9, 6), (10, 6)] {
            assertColor(on.color(atPx: pixel), (0.75, 0.234, 0.16), accuracy: 1.0e-6, "warning is solid at \(pixel)")
        }
        // Caution: mix(tint, caution, 0.7 x (0.35 or 1)); the stroke is on where fract((x + 0.5 + y + 0.5) / 8) >= 0.5.
        var strokes = 0
        for x in 8 ..< 24 {
            let isStroke = (x + 20 + 1) % 8 >= 4
            strokes += isStroke ? 1 : 0
            assertColor(on.color(atPx: (x, 20)), isStroke ? (0.82, 0.675, 0.16) : (0.547, 0.56125, 0.251), accuracy: 1.0e-6,
                        "caution is hatched at x = \(x)")
        }
        XCTAssertEqual(strokes, 8, "a 16 pixel run crosses two periods: half stroke, half gap")
        XCTAssertEqual(on.color(atPx: (30, 36)), tint, "under the caution threshold: tint only")
        assertColor(on.color(atPx: (30, 44)), (0.75, 0.234, 0.16), accuracy: 1.0e-6, "AT the warning threshold is warning")
        assertColor(on.color(atPx: (7, 52)), (0.82, 0.675, 0.16), accuracy: 1.0e-6, "AT the caution threshold is caution (on a stroke)")

        var offUniforms = world
        offUniforms.awareOn = 0
        let off = raster(offUniforms)
        for pixel in [(9, 5), (11, 20), (12, 20), (30, 44), (11, 52)] {
            XCTAssertEqual(off.color(atPx: pixel), tint, "awareness off leaves no band colour at \(pixel)")
        }
    }

    func testContourInkNeedsASlopeAndSkipsSeaLevel() {
        var world = Self.mapUniforms()
        world.contourStrength = 0.35
        let tint = Flight3DColor(r: 0.5, g: 0.6, b: 0.4, a: 1)
        func raster(_ heightM: (Double, Double) -> Double) -> Flight3DSoftRaster {
            var picture = Picture(world: world)
            picture.draw(Self.ground(heightM, tint), kind: .terrain, shader: .terrain, space: .world)
            return picture.raster
        }
        // A 50 % slope rising east through 152.4 m at x = 0: 5 m, or 0.0328 contour steps, a pixel. Pixels 31
        // and 32 are centred half a pixel from the line: coverage = 1 - smoothstep(0.1, 1.1, 0.5) = 0.648, so
        // the tint is multiplied by 1 - 0.35 x 0.648 = 0.7732.
        let slope = raster { x, _ in 152.4 + 0.5 * x }
        let inked: RGB = (0.5 * 0.7732, 0.6 * 0.7732, 0.4 * 0.7732)
        assertColor(slope.color(atPx: (32, 20)), inked, "half a pixel east of the 500 ft line")
        assertColor(slope.color(atPx: (31, 40)), inked, "half a pixel west of it")
        assertColor(slope.color(atPx: (33, 20)), Self.rgb(tint), "1.5 pixels away is outside a line 0.6 pixels wide each side")
        assertColor(slope.color(atPx: (10, 20)), Self.rgb(tint))

        XCTAssertEqual(raster { _, _ in 152.4 }.color(atPx: (32, 20)), tint,
                       "flat ground exactly AT a contour height: the slope gate keeps the ink off")

        // The same slope through 0 m at x = 0. Index 0 is sea level: no ink there, full ink on index 1 at 304.8 m.
        let coast = raster { x, _ in 0.5 * x }
        assertColor(coast.color(atPx: (32, 20)), Self.rgb(tint), "no contour at sea level")
        assertColor(coast.color(atPx: (31, 20)), Self.rgb(tint))
        assertColor(coast.color(atPx: (62, 20)), (0.5 * 0.65, 0.6 * 0.65, 0.4 * 0.65), "pixel 62 is 0.02 pixels from the 304.8 m line")

        // Half way up the gate: 5.5e-5 contour steps a pixel is smoothstep(1e-5, 1e-4, .) = 0.5 of the ink.
        let gentle = raster { x, _ in 152.4 + 5.5e-5 * 15.24 * x }
        assertColor(gentle.color(atPx: (32, 20)), (0.5 * 0.8866, 0.6 * 0.8866, 0.4 * 0.8866), accuracy: 2.0e-3,
                    "the gate opens between contourGateLo and ten times it")
    }

    func testContourWidthUsesForwardDifferencesOnTheTrianglesOwnPlane() {
        var world = Self.mapUniforms()
        world.contourStrength = 0.35
        let tint = Flight3DColor(r: 0.5, g: 0.6, b: 0.4, a: 1)
        // 3 m a pixel to the right and 4 m a pixel down: fwidth is |3| + |4| = 7 m, not the 5 m of the gradient.
        // Pixel (32, 31) is centred on x = 5, y = 5, which is 3.5 m above the line: half of fwidth, so 0.648.
        var both = Picture(world: world)
        both.draw(Self.ground({ x, y in 152.4 + 0.3 * x + 0.4 * y }, tint), kind: .terrain, shader: .terrain, space: .world)
        assertColor(both.raster.color(atPx: (32, 31)), (0.5 * 0.7732, 0.6 * 0.7732, 0.4 * 0.7732),
                    "fwidth is the sum of the two one-pixel differences")

        // West of x = 0 a 50 % slope, east of it flat. Pixel 31 is the last one on the slope; the pixel to its
        // right belongs to the flat ground, but the difference is taken on the slope's own plane: still 5 m.
        var edge = Picture(world: world)
        edge.draw(Self.ground({ x, _ in 152.4 + 0.5 * (x + 10) }, tint, x1: 0) + Self.ground({ _, _ in 157.4 }, tint, x0: 0),
                  kind: .terrain, shader: .terrain, space: .world)
        assertColor(edge.raster.color(atPx: (31, 20)), (0.5 * 0.7732, 0.6 * 0.7732, 0.4 * 0.7732),
                    "the derivative does not look across the edge at the neighbouring triangle")
        assertColor(edge.raster.color(atPx: (32, 20)), Self.rgb(tint), "and the flat side has no slope, so no ink")
    }

    func testGridHasItsOwnEastAndNorthSpacingAndFadesBeforeItAliases() {
        var world = Self.mapUniforms()
        world.contourStrength = 0.35
        world.gridSpacingEastM = 200
        world.gridSpacingNorthM = 300
        world.gridStrength = 0.5
        world.gridColor = Self.white
        let tint = Flight3DColor(r: 0.2, g: 0.3, b: 0.1, a: 1)
        func raster(_ uniforms: Uniforms) -> Flight3DSoftRaster {
            var picture = Picture(world: uniforms)
            picture.draw(Self.ground({ _, _ in 50 }, tint), kind: .terrain, shader: .terrain, space: .world)
            return picture.raster
        }
        let grid = raster(world)
        // Half a pixel from a line the coverage is 0.648 (see the contour test), mixed in at 0.5.
        let lined = Self.mix(Self.rgb(tint), (1, 1, 1), 0.324)
        assertColor(grid.color(atPx: (51, 20)), lined, "x = 195 m is half a pixel from the 200 m line")
        assertColor(grid.color(atPx: (20, 1)), lined, "y = 305 m is half a pixel from the 300 m line")
        assertColor(grid.color(atPx: (62, 20)), Self.rgb(tint), "x = 305 m: there is no east line every 300 m")
        assertColor(grid.color(atPx: (20, 11)), Self.rgb(tint), "y = 205 m: there is no north line every 200 m")
        assertColor(grid.color(atPx: (41, 20)), Self.rgb(tint), "between lines")
        assertColor(grid.color(atPx: (31, 31)), lined, "where two lines cross the ink is the larger, not the sum")

        var fine = world
        fine.gridSpacingEastM = 20
        assertColor(raster(fine).color(atPx: (51, 20)), Self.rgb(tint), "a line every two pixels has faded out completely")
    }

    func testHazeAndRingFadeTerrainToTheHazeColourAboutTheFadeCentre() {
        var world = Self.mapUniforms()
        world.hazeDistanceM = 200
        world.hazeMax = 0.85
        world.ringStartM = 250
        world.ringEndM = 310
        world.hazeColor = Flight3DColor(r: 0.79, g: 0.84, b: 0.88, a: 1)
        let tint = Flight3DColor(r: 0.3, g: 0.4, b: 0.2, a: 1)
        func raster(_ uniforms: Uniforms) -> Flight3DSoftRaster {
            var picture = Picture(world: uniforms)
            picture.draw(Self.ground({ _, _ in 20 }, tint), kind: .terrain, shader: .terrain, space: .world)
            return picture.raster
        }
        func distanceM(_ pixel: Flight3DSoftRaster.Pixel, from centreX: Double = 0) -> Double {
            let x = 10 * (Double(pixel.x) - 31.5) - centreX, y = 10 * (31.5 - Double(pixel.y))
            return (x * x + y * y).squareRoot()
        }
        let faded = raster(world), from = Self.rgb(tint), to = Self.rgb(world.hazeColor)

        let near = distanceM((42, 31))                                     // 105 m out
        assertColor(faded.color(atPx: (42, 31)), Self.mix(from, to, 1 - exp(-(near / 200) * (near / 200))), "haze = 1 - exp(-(d / D)^2)")
        XCTAssertEqual(1 - exp(-(near / 200) * (near / 200)), 0.2414, accuracy: 1.0e-3)
        assertColor(faded.color(atPx: (60, 31)), Self.mix(from, to, 0.85), "285 m out: haze alone would be 0.87, capped at hazeMax")
        let ring = Self.smoothstep(250, 310, distanceM((62, 31)))          // 305 m out
        XCTAssertGreaterThan(ring, 0.95)
        assertColor(faded.color(atPx: (62, 31)), Self.mix(from, to, ring), "inside the ring band the larger of haze and ring is used")
        assertColor(faded.color(atPx: (63, 31)), to, accuracy: 1.0e-6, "beyond the ring end there is only the haze colour")

        var moved = world
        moved.fadeCentreX = 100
        let fromCentre = distanceM((42, 31), from: 100)                    // now 7 m out
        assertColor(raster(moved).color(atPx: (42, 31)), Self.mix(from, to, 1 - exp(-(fromCentre / 200) * (fromCentre / 200))),
                    "distance is measured from the fade centre, not from the origin")
        XCTAssertLessThan(fromCentre, 8)
    }

    // MARK: - The solid formula

    func testSolidFragmentHazesColourAndRingFadesAlpha() {
        var world = Self.mapUniforms()
        world.hazeDistanceM = 200
        world.hazeMax = 0.85
        world.ringStartM = 250
        world.ringEndM = 310
        world.hazeColor = Flight3DColor(r: 0.79, g: 0.84, b: 0.88, a: 1)
        let clear = Flight3DColor(r: 0, g: 0, b: 0.5, a: 1)
        var picture = Picture(clear: clear, world: world)
        picture.draw(Self.ground({ _, _ in 20 }, Flight3DColor(r: 1, g: 0, b: 0, a: 0.8)), kind: .airspaceVolume, source: .airspace,
                     blend: .alpha, space: .world)
        let raster = picture.raster
        let red: RGB = (1, 0, 0), haze = Self.rgb(world.hazeColor), behind = Self.rgb(clear)

        // 105 m out: colour hazed by 0.2414, alpha untouched.
        let nearDistance = (105.0 * 105.0 + 5.0 * 5.0).squareRoot()
        let nearHaze = 1 - exp(-(nearDistance / 200) * (nearDistance / 200))
        assertColor(raster.color(atPx: (42, 31)), Self.mix(behind, Self.mix(red, haze, nearHaze), 0.8), "haze changes the colour only")
        XCTAssertEqual(raster.transmission(atPx: (42, 31)), 0.2, accuracy: 1.0e-6)

        // 305 m out: haze at its cap on the colour, alpha x (1 - ring).
        let ring = Self.smoothstep(250, 310, (305.0 * 305.0 + 5.0 * 5.0).squareRoot())
        let alpha = 0.8 * (1 - ring)
        assertColor(raster.color(atPx: (62, 31)), Self.mix(behind, Self.mix(red, haze, 0.85), alpha), "the ring fade changes alpha only")
        XCTAssertEqual(raster.transmission(atPx: (62, 31)), 1 - alpha, accuracy: 1.0e-6)

        XCTAssertEqual(raster.color(atPx: (63, 31)), clear, "beyond the ring end a solid fragment is fully transparent")
        XCTAssertEqual(raster.transmission(atPx: (63, 31)), 1)
        XCTAssertEqual(raster.sample(atPx: (63, 31)).fragmentCount, 1, "it is still a fragment: it only weighs nothing")
    }

    // MARK: - What the renderer refuses

    func testFrameOfAnotherEpochDrawsTheClearColourOnly() {
        var picture = Picture(clear: Self.blue)
        picture.frame.epoch = 7
        picture.draw(Self.pixelRect(0, 0, 64, 64, Self.red))
        let own = Flight3DSoftRaster(frame: picture.frame, uploadedEpoch: 7)
        XCTAssertEqual(own.color(atPx: (32, 32)), Self.red)
        let stale = Flight3DSoftRaster(frame: picture.frame, uploadedEpoch: 6)
        XCTAssertEqual(stale.color(atPx: (32, 32)), Self.blue, "the renderer clears rather than draw a frame over another scene's buffers")
        XCTAssertEqual(stale.sample(atPx: (32, 32)).fragmentCount, 0)
        XCTAssertNil(stale.project(F3Vec3(x: 0, y: 0, z: 0.5)))
    }

    func testBatchWhoseRangePassesItsSourceIsSkippedAndSoIsATriangleWithNoVertex() {
        var picture = Picture()
        picture.draw(Self.pixelRect(0, 0, 32, 64, Self.red))
        picture.draw(Self.pixelRect(32, 0, 64, 64, Self.green))
        picture.frame.batches[0].indexCount = 13                       // one more index than the source holds
        XCTAssertEqual(picture.raster.color(atPx: (16, 32)), Self.black, "the whole batch is skipped, as the renderer skips it")
        XCTAssertEqual(picture.raster.color(atPx: (48, 32)), Self.green, "and the next batch is still drawn")

        picture.frame.batches[0].indexCount = 6
        picture.frame.batches[0].indexStart = -3
        XCTAssertEqual(picture.raster.color(atPx: (16, 32)), Self.black)
        picture.frame.batches[0].indexStart = 0
        picture.frame.batches[0].indexCount = 0
        XCTAssertEqual(picture.raster.color(atPx: (16, 32)), Self.black, "an empty batch draws nothing")

        picture.frame.batches[0].indexCount = 6
        XCTAssertEqual(picture.raster.color(atPx: (16, 20)), Self.red)
        picture.frame.dynamicIndices[4] = 99                           // the second triangle names a vertex that does not exist
        XCTAssertEqual(picture.raster.color(atPx: (16, 20)), Self.black, "that triangle is left out")
        XCTAssertEqual(picture.raster.color(atPx: (16, 44)), Self.red, "the other triangle of the batch stays")

        var bare = Flight3DFrame()
        bare.widthPx = 64
        bare.heightPx = 64
        bare.uniforms = []
        XCTAssertEqual(Flight3DSoftRaster(frame: bare).color(atPx: (3, 3)), bare.clearColor, "a frame with no uniform blocks is an empty picture")
    }

    // MARK: - Uniform blocks

    func testUniformsRoundTripThroughABlockAtTheSlotOffsets() {
        var u = Uniforms()
        u.viewProjection = Self.camera(eye: F3Vec3(x: 3, y: -4, z: 5), pitchDownDeg: 12)
        u.fadeCentreX = 11; u.fadeCentreY = -12; u.hazeDistanceM = 13; u.hazeMax = 0.14
        u.ringStartM = 15; u.ringEndM = 16; u.contourIntervalM = 17; u.contourStrength = 0.18
        u.gridSpacingEastM = 19; u.gridSpacingNorthM = 20; u.gridStrength = 0.21; u.lineHalfWidthPx = 0.22
        u.cautionAtOrAboveM = 23; u.warningAtOrAboveM = 24; u.awareOn = 1; u.awareMix = 0.25
        u.hazeColor = Flight3DColor(r: 0.26, g: 0.27, b: 0.28, a: 1); u.hatchPeriodPx = 29
        u.gridColor = Flight3DColor(r: 0.30, g: 0.31, b: 0.32, a: 1); u.contourGateLo = 0.33
        u.cautionColor = Flight3DColor(r: 0.34, g: 0.35, b: 0.36, a: 1); u.hatchLow = 0.37
        u.warningColor = Flight3DColor(r: 0.38, g: 0.39, b: 0.40, a: 1)
        var floats = [Float](repeating: -1, count: Flight3DLimits.uniformBlockCount * Flight3DLimits.uniformBlockFloats)
        u.write(into: &floats, block: 0)

        XCTAssertEqual(Array(floats[16 ..< 32]), [11, -12, 13, 0.14, 15, 16, 17, 0.18, 19, 20, 0.21, 0.22, 23, 24, 1, 0.25])
        XCTAssertEqual(Array(floats[32 ..< 48]), [0.26, 0.27, 0.28, 29, 0.30, 0.31, 0.32, 0.33, 0.34, 0.35, 0.36, 0.37, 0.38, 0.39, 0.40, 0])
        XCTAssertEqual(floats[Flight3DUniformSlot.aware + 2], 1, "the slot table and the field names agree")
        XCTAssertEqual(floats[Flight3DUniformSlot.hazeColor + 3], 29, "the fourth float of the haze colour is the hatch period")
        XCTAssertEqual(floats[Flight3DUniformSlot.gridColor + 3], 0.33, "of the grid colour, the contour gate")
        XCTAssertEqual(floats[Flight3DUniformSlot.cautionColor + 3], 0.37, "of the caution colour, the hatch floor")
        XCTAssertTrue(floats[48...].allSatisfy { $0 == -1 }, "floats past the used part of block 0, and block 1, are not touched")

        var core = [Float](repeating: 0, count: 16)
        u.viewProjection.write(into: &core, at: 0)
        XCTAssertEqual(Array(floats[0 ..< 16]), core, "the matrix is written by the core's own writer")

        let back = Uniforms(reading: floats, block: 0)
        var again = [Float](repeating: -1, count: floats.count)
        back.write(into: &again, block: 0)
        XCTAssertEqual(again, floats, "what is read back writes the same floats")
        XCTAssertEqual(back.cautionAtOrAboveM, 23)
        XCTAssertEqual(back.hazeColor, u.hazeColor)

        u.write(into: &floats, block: 1)
        XCTAssertEqual(Array(floats[64 ..< 112]), Array(floats[0 ..< 48]), "block 1 starts 64 floats in")
    }

    func testDefaultUniformsAreTheBlockTheEngineWritesForClipSpace() {
        var floats = [Float](repeating: -1, count: Flight3DLimits.uniformBlockCount * Flight3DLimits.uniformBlockFloats)
        Uniforms().write(into: &floats, block: 1)
        var want = [Float](repeating: 0, count: 48)
        want[0] = 1; want[5] = 1; want[10] = 1; want[15] = 1                // identity
        want[18] = 1                                                        // fade (0, 0, 1, 0): haze capped at 0
        want[20] = 1.0e30; want[21] = 2.0e30; want[22] = 1                  // ring (1e30, 2e30, 1, 0): never reached
        XCTAssertEqual(Array(floats[64 ..< 112]), want)
        XCTAssertEqual(Flight3DFrame().uniforms.count, floats.count)
    }

    // MARK: - Frame dump

    private struct Dumped: Decodable {
        enum Value: Decodable, Equatable {
            case number(Double)
            case list([Double])

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let number = try? container.decode(Double.self) {
                    self = .number(number)
                } else {
                    self = .list(try container.decode([Double].self))
                }
            }
        }

        struct Batch: Decodable {
            let name: String
            let primitive: String
            let depthTest: Bool
            let depthWrite: Bool
            let blend: String
            let cull: String
            let stride: Int
            let space: String
            let shader: String?
            let vertices: String
            let indices: String
        }

        struct Label: Decodable {
            let x: Double
            let y: Double
            let text: String
            let color: [Double]
        }

        let width: Int
        let height: Int
        let clearColor: [Double]
        let viewProjection: [Double]
        let uniforms: [String: Value]
        let batches: [Batch]
        let labels: [Label]
    }

    /// A dumped number as the Float it was written from (a Float prints as its shortest decimal, which reads
    /// back as a Double next to, not equal to, the decimal the test wrote).
    private static func float(_ value: Dumped.Value) -> Float? {
        if case .number(let number) = value { return Float(number) }
        return nil
    }

    /// Little-endian 32-bit words out of base64, read byte by byte so the test does not lean on this machine.
    private static func words(_ base64: String) -> [UInt32] {
        let bytes = [UInt8](Data(base64Encoded: base64) ?? Data())
        var out: [UInt32] = []
        out.reserveCapacity(bytes.count / 4)
        var at = 0
        while at + 3 < bytes.count {
            // One term per line: written as a single expression this does not type-check in reasonable time.
            var word = UInt32(bytes[at])
            word |= UInt32(bytes[at + 1]) << 8
            word |= UInt32(bytes[at + 2]) << 16
            word |= UInt32(bytes[at + 3]) << 24
            out.append(word)
            at += 4
        }
        return out
    }

    /// One batch of each flavour the dump tells apart, and one the renderer would refuse.
    private static func dumpFixture() -> (picture: Picture, labels: [Flight3DLabel]) {
        var world = mapUniforms()
        world.fadeCentreX = 40; world.fadeCentreY = -30; world.hazeDistanceM = 7_000; world.hazeMax = 0.85
        world.ringStartM = 5_000; world.ringEndM = 6_000; world.contourStrength = 0.35
        world.gridSpacingEastM = 1_300; world.gridSpacingNorthM = 1_852; world.gridStrength = 0.16
        world.awareOn = 1; world.cautionAtOrAboveM = 450; world.warningAtOrAboveM = .infinity; world.awareMix = 0.7
        world.hatchPeriodPx = 8; world.hatchLow = 0.35
        world.hazeColor = Flight3DColor(r: 0.5, g: 0.25, b: 0.125, a: 1)
        var picture = Picture(widthPx: 64, heightPx: 48, clear: Flight3DColor(r: 0.25, g: 0.5, b: 0.75, a: 1), world: world)
        picture.frame.eye = F3Vec3(x: 1, y: 2, z: 3)
        // A static mesh of two cells, four vertices and six indices each, as the terrain mesh is laid out.
        // The batch draws the second cell only.
        for cell in 0 ..< 2 {
            let x = Float(cell * 100), first = UInt32(cell * 4)
            for (dx, dy) in [(Float(0), Float(0)), (100, 0), (100, 100), (0, 100)] {
                picture.terrain.vertices += [x + dx, dy, 10, 0.5, 0.5, 0.5, 1, Float(300 + cell * 200)]
            }
            picture.terrain.indices += [first, first + 1, first + 2, first, first + 2, first + 3]
        }
        picture.frame.batches.append(Flight3DBatch(kind: .terrain, source: .terrain, shader: .terrain, blend: .opaque, depthTest: true,
                                                   depthWrite: true, cull: .none, space: .world, indexStart: 6, indexCount: 6))
        picture.draw(pixelRect(0, 0, 8, 8, red), kind: .airspaceVolume, source: .airspace, blend: .alpha, depthTest: true,
                     cull: .front, space: .world)
        picture.draw(pixelRect(0, 0, 8, 8, green), kind: .ribbonsTested, blend: .alpha, depthTest: true, space: .clip)
        picture.frame.batches.append(Flight3DBatch(kind: .ghosts, source: .dynamic, shader: .solid, blend: .alpha, depthTest: false,
                                                   depthWrite: false, cull: .none, space: .world, indexStart: 0, indexCount: 99))
        let labels = [Flight3DLabel(id: "own", text: "SFC \"quoted\"", kind: .ownshipState, xPt: 10, yPt: 20, slot: 0),
                      Flight3DLabel(id: "as-1", text: "DEMO B 100/SFC", kind: .airspace, xPt: 3, yPt: 4, slot: 1)]
        return (picture, labels)
    }

    /// Dumps into a folder of its own, reads the file back and removes the folder.
    private static func dumpedBack(_ picture: Picture, labels: [Flight3DLabel] = [],
                                   pxPerPt: Double = 1) throws -> (file: Dumped, text: String, fileName: String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flight3d-dump-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try XCTUnwrap(try picture.raster.dump(to: "frame", labels: labels, pxPerPt: pxPerPt, directory: folder.path))
        let data = try Data(contentsOf: url)
        return (try JSONDecoder().decode(Dumped.self, from: data), String(decoding: data, as: UTF8.self), url.lastPathComponent)
    }

    func testDumpHoldsTheFrameEveryUniformByNameAndTheLabels() throws {
        let fixture = Self.dumpFixture()
        let back = try Self.dumpedBack(fixture.picture, labels: fixture.labels, pxPerPt: 1.5)
        let dumped = back.file
        XCTAssertEqual(back.fileName, "frame.json")
        XCTAssertEqual(dumped.width, 64)
        XCTAssertEqual(dumped.height, 48)
        XCTAssertEqual(dumped.clearColor, [0.25, 0.5, 0.75, 1])
        XCTAssertEqual(dumped.viewProjection.map { Float($0) }, Array(fixture.picture.frame.uniforms[0 ..< 16]),
                       "block 0's matrix, column-major")

        let names = ["fadeCentre", "hazeDistanceM", "hazeMax", "ringStartM", "ringEndM", "contourIntervalM", "contourStrength",
                     "contourGateLo", "gridSpacingEastM", "gridSpacingNorthM", "gridStrength", "lineHalfWidthPx", "awareOn",
                     "cautionAtOrAboveM", "warningAtOrAboveM", "awareMix", "hatchPeriodPx", "hatchLow", "hazeColor", "gridColor",
                     "cautionColor", "warningColor", "eye"]
        XCTAssertEqual(dumped.uniforms.keys.sorted(), names.sorted(), "every field of block 0 by name, and the eye")
        XCTAssertEqual(dumped.uniforms["fadeCentre"], .list([40, -30]))
        XCTAssertEqual(dumped.uniforms["hazeDistanceM"], .number(7_000))
        XCTAssertEqual(dumped.uniforms["hazeMax"].flatMap(Self.float), 0.85)
        XCTAssertEqual(dumped.uniforms["ringStartM"], .number(5_000))
        XCTAssertEqual(dumped.uniforms["ringEndM"], .number(6_000))
        XCTAssertEqual(dumped.uniforms["contourIntervalM"].flatMap(Self.float), 152.4)
        XCTAssertEqual(dumped.uniforms["contourStrength"].flatMap(Self.float), 0.35)
        XCTAssertEqual(dumped.uniforms["contourGateLo"].flatMap(Self.float), 1.0e-5)
        XCTAssertEqual(dumped.uniforms["gridSpacingEastM"], .number(1_300))
        XCTAssertEqual(dumped.uniforms["gridSpacingNorthM"], .number(1_852))
        XCTAssertEqual(dumped.uniforms["gridStrength"].flatMap(Self.float), 0.16)
        XCTAssertEqual(dumped.uniforms["lineHalfWidthPx"].flatMap(Self.float), 0.6)
        XCTAssertEqual(dumped.uniforms["awareOn"], .number(1))
        XCTAssertEqual(dumped.uniforms["cautionAtOrAboveM"], .number(450))
        XCTAssertEqual(dumped.uniforms["warningAtOrAboveM"], .number(Double(Float.greatestFiniteMagnitude)),
                       "a threshold at infinity is written as the largest Float: JSON has no infinity")
        XCTAssertEqual(dumped.uniforms["awareMix"].flatMap(Self.float), 0.7)
        XCTAssertEqual(dumped.uniforms["hatchPeriodPx"], .number(8))
        XCTAssertEqual(dumped.uniforms["hatchLow"].flatMap(Self.float), 0.35)
        XCTAssertEqual(dumped.uniforms["hazeColor"], .list([0.5, 0.25, 0.125]))
        XCTAssertEqual(dumped.uniforms["eye"], .list([1, 2, 3]))

        XCTAssertEqual(dumped.labels.map(\.text), ["SFC \"quoted\"", "DEMO B 100/SFC"])
        XCTAssertEqual(dumped.labels.map(\.x), [15, 4.5], "points times the viewport scale")
        XCTAssertEqual(dumped.labels.map(\.y), [30, 6])
        let palette = Flight3DPalette.make(.day)
        XCTAssertEqual(dumped.labels[0].color.map { Float($0) }, [palette.labelText.r, palette.labelText.g, palette.labelText.b])
        XCTAssertEqual(dumped.labels[1].color.map { Float($0) }, [palette.labelDim.r, palette.labelDim.g, palette.labelDim.b],
                       "airspace names are drawn dim, as on the screen")
    }

    func testDumpWritesOneBatchPerDrawnBatchWithOnlyTheVerticesItUses() throws {
        let fixture = Self.dumpFixture()
        let back = try Self.dumpedBack(fixture.picture)
        let batches = back.file.batches
        XCTAssertEqual(batches.map(\.name), ["terrain", "airspaceVolume", "ribbonsTested"],
                       "one per batch the renderer draws; the batch whose range passes its source is left out")
        XCTAssertTrue(batches.allSatisfy { $0.primitive == "triangles" && $0.stride == 8 })
        XCTAssertEqual(batches.map(\.shader), ["terrain", "haze", nil])
        XCTAssertEqual(batches.map(\.space), ["world", "world", "clip"])
        XCTAssertEqual(batches.map(\.blend), ["opaque", "alpha", "alpha"])
        XCTAssertEqual(batches.map(\.cull), ["none", "front", "none"])
        XCTAssertEqual(batches.map(\.depthTest), [true, true, true])
        XCTAssertEqual(batches.map(\.depthWrite), [true, false, false])
        XCTAssertTrue(back.text.contains("\"shader\":null"), "null is written for a clip-space batch, not left out")
        XCTAssertTrue(back.file.labels.isEmpty)

        // The terrain batch draws the SECOND cell only: its four vertices come first and the indices count from 0.
        let floats = Self.words(batches[0].vertices).map { Float(bitPattern: $0) }
        XCTAssertEqual(floats, Array(fixture.picture.terrain.vertices[32 ..< 64]), "only the vertices the batch uses, as 32-bit floats")
        XCTAssertEqual(Self.words(batches[0].indices), [0, 1, 2, 0, 2, 3])
        XCTAssertEqual(floats[7], 500, "aux travels with the vertex")
        XCTAssertEqual(Self.words(batches[2].vertices).count, 6 * 8)
        XCTAssertEqual(Self.words(batches[2].indices), [0, 1, 2, 3, 4, 5])
    }

    func testDumpOfAFrameTheRendererWouldNotDrawHasNoBatches() throws {
        var fixture = Self.dumpFixture()
        fixture.picture.frame.epoch = 3
        let stale = Flight3DSoftRaster(frame: fixture.picture.frame, terrain: fixture.picture.terrain, airspace: fixture.picture.airspace,
                                       uploadedEpoch: 2)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("flight3d-dump-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try XCTUnwrap(try stale.dump(to: "stale", directory: folder.path))
        let dumped = try JSONDecoder().decode(Dumped.self, from: Data(contentsOf: url))
        XCTAssertTrue(dumped.batches.isEmpty, "the picture of a stale frame is the clear colour, in the dump as on the screen")
        XCTAssertEqual(dumped.clearColor, [0.25, 0.5, 0.75, 1])
    }

    // MARK: - One of everything

    /// Where things are in the made-up scene: metres east, north and up of its origin.
    private enum MadeUp {
        static let widthPx = 320
        static let heightPx = 240
        static let eye = F3Vec3(x: 0, y: -3_500, z: 1_900)
        static let ownship = F3Vec3(x: 0, y: 0, z: 1_300)
        static let contact = F3Vec3(x: 1_500, y: 1_800, z: 1_500)
        /// Behind the hill: the line of sight to it passes more than 100 m under the hill's near face.
        static let hiddenContact = F3Vec3(x: 900, y: 4_200, z: 450)
        static let hazeDistanceM = 7_000.0
        static let cellM = 500.0
        static let boxWestM = -2_400.0, boxEastM = -800.0, boxSouthM = 800.0, boxNorthM = 2_600.0, boxTopM = 1_600.0
        /// On the box's north wall, the far one from the eye.
        static let farWall = F3Vec3(x: -1_600, y: boxNorthM, z: 1_100)
        /// Points ON the mesh, not on the hill it samples: the middle of a cell's diagonal, whose height is the
        /// mean of the diagonal's two ends. The first cell is above the warning height, the second under caution.
        static let highGround = F3Vec3(x: 750, y: 2_250, z: (hillM(500, 2_000) + hillM(1_000, 2_500)) / 2)
        static let lowGround = F3Vec3(x: -750, y: 750, z: (hillM(-1_000, 500) + hillM(-500, 1_000)) / 2)

        /// The ground: a gentle rise to the north and one hill of about 990 m.
        static func hillM(_ x: Double, _ y: Double) -> Double {
            let dx = x - 600, dy = y - 2_600
            return 60 + 0.02 * (y + 1_500) + 850 * exp(-(dx * dx + dy * dy) / (1_100.0 * 1_100.0))
        }

        /// The eye looks north, 10 degrees down, through the lens the engine would use for this shape of frame.
        static var matrix: F3Mat4 {
            let aspect = Double(widthPx) / Double(heightPx)
            return Flight3DProjection.perspective(fovYDeg: Flight3DProjection.fovYDeg(aspect: aspect), aspect: aspect, nearM: 20, farM: 60_000)
                * Flight3DProjection.view(eye: eye, yawDeg: 0, pitchDownDeg: 10)
        }
    }

    private struct MadeUpScene {
        var picture: Picture
        var labels: [Flight3DLabel]
        var palette: Flight3DPalette
    }

    /// Block 0 with the limits the engine uses, this scene's camera and its two awareness heights.
    private static func madeUpUniforms(_ palette: Flight3DPalette) -> Uniforms {
        var u = Uniforms()
        u.viewProjection = MadeUp.matrix
        u.hazeDistanceM = MadeUp.hazeDistanceM; u.hazeMax = Flight3DLimits.hazeMax
        u.ringStartM = 5_200; u.ringEndM = 5_900
        u.contourIntervalM = Flight3DLimits.contourIntervalM; u.contourStrength = Flight3DLimits.contourStrength
        u.contourGateLo = Flight3DLimits.contourGateLo
        u.gridSpacingEastM = MadeUp.cellM; u.gridSpacingNorthM = MadeUp.cellM; u.gridStrength = Flight3DLimits.gridStrength
        u.lineHalfWidthPx = Flight3DLimits.lineHalfWidthPx
        u.awareOn = 1; u.cautionAtOrAboveM = 450; u.warningAtOrAboveM = 700; u.awareMix = Flight3DLimits.awarenessMix
        u.hatchPeriodPx = Flight3DLimits.hatchPeriodPt; u.hatchLow = Double(palette.cautionHatchLow)
        u.hazeColor = palette.sky; u.gridColor = palette.grid
        u.cautionColor = palette.caution; u.warningColor = palette.warning
        return u
    }

    /// 12 x 14 cells laid out as the terrain builder lays them: four vertices to a cell, so that aux (the
    /// height the cell is classified by, here the height at its middle) is the same at all of its corners.
    private static func addGround(to picture: inout Picture, _ palette: Flight3DPalette) {
        for row in 0 ..< 14 {
            for col in 0 ..< 12 {
                let x0 = -3_000 + MadeUp.cellM * Double(col), y0 = -1_500 + MadeUp.cellM * Double(row)
                let first = UInt32(picture.terrain.vertexCount), aux = Float(MadeUp.hillM(x0 + MadeUp.cellM / 2, y0 + MadeUp.cellM / 2))
                for (x, y) in [(x0, y0), (x0 + MadeUp.cellM, y0), (x0 + MadeUp.cellM, y0 + MadeUp.cellM), (x0, y0 + MadeUp.cellM)] {
                    let heightM = MadeUp.hillM(x, y), tint = palette.terrainTint(heightM: heightM)
                    picture.terrain.vertices += [Float(x), Float(y), Float(heightM), tint.r, tint.g, tint.b, 1, aux]
                }
                picture.terrain.indices += [first, first + 1, first + 2, first, first + 2, first + 3]
            }
        }
        picture.frame.batches.append(Flight3DBatch(kind: .terrain, source: .terrain, shader: .terrain, blend: .opaque, depthTest: true,
                                                   depthWrite: true, cull: .none, space: .world, indexStart: 0,
                                                   indexCount: picture.terrain.indices.count))
    }

    /// A contact: a diamond standing up, facing south towards the eye.
    private static func diamond(_ p: F3Vec3, _ color: Flight3DColor) -> [Corner] {
        let left = corner(p.x - 130, p.y, p.z, color), right = corner(p.x + 130, p.y, p.z, color)
        return [left, corner(p.x, p.y, p.z - 130, color), right, left, right, corner(p.x, p.y, p.z + 130, color)]
    }

    /// The aircraft: a flat dart pointing north.
    private static func dart(_ color: Flight3DColor) -> [Corner] {
        let p = MadeUp.ownship
        return [corner(p.x, p.y + 300, p.z, color), corner(p.x - 200, p.y - 150, p.z, color), corner(p.x + 200, p.y - 150, p.z, color)]
    }

    /// Four walls wound counter-clockwise seen from OUTSIDE and a ceiling in both windings, as the airspace
    /// mesh is wound; front-face culling then leaves the far walls and one ceiling.
    private static func airspaceBox(_ palette: Flight3DPalette) -> [Corner] {
        let wall = palette.airspace(.b).withAlpha(Flight3DLimits.wallAlpha)
        let cap = palette.airspace(.b).withAlpha(Flight3DLimits.ceilingCapAlpha)
        let west = MadeUp.boxWestM, east = MadeUp.boxEastM, south = MadeUp.boxSouthM, north = MadeUp.boxNorthM, top = MadeUp.boxTopM
        func quad(_ a: (Double, Double, Double), _ b: (Double, Double, Double), _ c: (Double, Double, Double),
                  _ d: (Double, Double, Double), _ color: Flight3DColor) -> [Corner] {
            let ca = corner(a.0, a.1, a.2, color), cc = corner(c.0, c.1, c.2, color)
            return [ca, corner(b.0, b.1, b.2, color), cc, ca, cc, corner(d.0, d.1, d.2, color)]
        }
        return quad((west, south, 0), (east, south, 0), (east, south, top), (west, south, top), wall)
            + quad((east, south, 0), (east, north, 0), (east, north, top), (east, south, top), wall)
            + quad((east, north, 0), (west, north, 0), (west, north, top), (east, north, top), wall)
            + quad((west, north, 0), (west, south, 0), (west, south, top), (west, north, top), wall)
            + quad((west, south, top), (east, south, top), (east, north, top), (west, north, top), cap)
            + quad((west, south, top), (west, north, top), (east, north, top), (east, south, top), cap)
    }

    /// A quad `widthPx` wide from a to b, projected here (NDC, w = 1), as line ribbons reach the renderer.
    private static func ribbon(_ a: F3Vec3, _ b: F3Vec3, widthPx: Double, _ color: Flight3DColor) -> [Corner] {
        let ca = MadeUp.matrix.transform(a), cb = MadeUp.matrix.transform(b)
        guard ca.w > 1, cb.w > 1 else { return [] }
        let ax = ca.x / ca.w, ay = ca.y / ca.w, bx = cb.x / cb.w, by = cb.y / cb.w
        let w = Double(MadeUp.widthPx), h = Double(MadeUp.heightPx)
        let dx = (bx - ax) * w / 2, dy = (by - ay) * h / 2
        let length = (dx * dx + dy * dy).squareRoot()
        guard length > 0.01 else { return [] }
        let nx = -dy / length * widthPx / w, ny = dx / length * widthPx / h
        let a0 = corner(ax + nx, ay + ny, ca.z / ca.w, color), a1 = corner(ax - nx, ay - ny, ca.z / ca.w, color)
        let b0 = corner(bx + nx, by + ny, cb.z / cb.w, color), b1 = corner(bx - nx, by - ny, cb.z / cb.w, color)
        return [a0, a1, b1, a0, b1, b0]
    }

    /// A route draped 30 m over the ground that passes east of the hill. The shader does not haze a
    /// clip-space batch: a ribbon's colour is hazed where it is built, here at each piece's middle.
    private static func routeRibbons(_ palette: Flight3DPalette) -> [Corner] {
        let route = [F3Point2(x: -400, y: -1_400), F3Point2(x: -100, y: 900), F3Point2(x: 2_400, y: 3_600), F3Point2(x: 2_600, y: 4_400)]
        let piecesPerLeg = 12
        var out: [Corner] = []
        for leg in 0 ..< route.count - 1 {
            let from = route[leg], to = route[leg + 1]
            func draped(_ piece: Int) -> F3Vec3 {
                let t = Double(piece) / Double(piecesPerLeg), x = from.x + (to.x - from.x) * t, y = from.y + (to.y - from.y) * t
                return F3Vec3(x: x, y: y, z: MadeUp.hillM(x, y) + 30)
            }
            for piece in 0 ..< piecesPerLeg {
                let a = draped(piece), b = draped(piece + 1)
                let q = ((a.x + b.x) * (a.x + b.x) + (a.y + b.y) * (a.y + b.y)).squareRoot() / 2 / MadeUp.hazeDistanceM
                let hazed = mix(rgb(palette.route), rgb(palette.sky), 1 - exp(-q * q))
                out += ribbon(a, b, widthPx: 3, Flight3DColor(r: Float(hazed.r), g: Float(hazed.g), b: Float(hazed.b), a: 1))
            }
        }
        return out
    }

    private static func madeUpLabels() -> [Flight3DLabel] {
        let viewport = Flight3DViewport(widthPt: Double(MadeUp.widthPx), heightPt: Double(MadeUp.heightPx), scale: 1, topInsetPt: 0,
                                        bottomInsetPt: 0)
        func label(_ id: String, _ text: String, _ kind: Flight3DLabelKind, at p: F3Vec3) -> Flight3DLabel {
            let at = viewport.point(MadeUp.matrix.transform(p)) ?? (xPt: 0, yPt: 0)
            return Flight3DLabel(id: id, text: text, kind: kind, xPt: Int(at.xPt) + 8, yPt: Int(at.yPt) - 6, slot: 0)
        }
        return [label("c1", "DEMO1 +02", .traffic, at: MadeUp.contact), label("c2", "DEMO2 old 20 s", .trafficOld, at: MadeUp.hiddenContact),
                label("as-0", "DEMO B 52/SFC", .airspace, at: F3Vec3(x: MadeUp.boxWestM, y: MadeUp.boxNorthM, z: MadeUp.boxTopM))]
    }

    /// One of everything the renderer draws, in the engine's batch order and small enough to read: ground
    /// with a hill that is warning at the top and caution on its shoulder, an aircraft, a contact in the open
    /// and one behind the hill, a box of airspace, lines on the ground, a line drawn on top, three labels.
    private static func madeUpScene() -> MadeUpScene {
        let palette = Flight3DPalette.make(.day)
        var picture = Picture(widthPx: MadeUp.widthPx, heightPx: MadeUp.heightPx, clear: palette.sky, world: madeUpUniforms(palette))
        picture.frame.eye = MadeUp.eye
        picture.frame.viewProjection = MadeUp.matrix
        addGround(to: &picture, palette)
        let contact = MadeUp.contact, hidden = MadeUp.hiddenContact, ghostAlpha = Flight3DLimits.ghostAlpha
        picture.draw(diamond(contact, palette.traffic) + diamond(hidden, palette.traffic), kind: .trafficSolid, depthTest: true,
                     depthWrite: true, space: .world)
        picture.draw(dart(palette.ownship(.normal)), kind: .ownshipSolid, depthTest: true, depthWrite: true, space: .world)
        picture.draw(airspaceBox(palette), kind: .airspaceVolume, source: .airspace, blend: .alpha, depthTest: true, cull: .front,
                     space: .world)
        // Every glyph again, translucent and untested, so that what the ground hides is still seen.
        picture.draw(diamond(contact, palette.traffic.withAlpha(ghostAlpha)) + diamond(hidden, palette.traffic.withAlpha(ghostAlpha))
                     + dart(palette.ownship(.normal).withAlpha(ghostAlpha)), kind: .ghosts, blend: .alpha, space: .world)
        // Depth-tested lines: the drop line under the aircraft, and the route.
        let underOwnship = F3Vec3(x: MadeUp.ownship.x, y: MadeUp.ownship.y, z: MadeUp.hillM(MadeUp.ownship.x, MadeUp.ownship.y))
        picture.draw(ribbon(MadeUp.ownship, underOwnship, widthPx: 1.5, palette.ownship(.normal)) + routeRibbons(palette),
                     kind: .ribbonsTested, blend: .alpha, depthTest: true, space: .clip)
        // A line on top of everything: the stalk of the hidden contact, faint, seen through the hill.
        let underHidden = F3Vec3(x: hidden.x, y: hidden.y, z: MadeUp.hillM(hidden.x, hidden.y))
        picture.draw(ribbon(hidden, underHidden, widthPx: 1.5, palette.traffic.withAlpha(0.3)), kind: .ribbonsOnTop, blend: .alpha,
                     space: .clip)
        return MadeUpScene(picture: picture, labels: madeUpLabels(), palette: palette)
    }

    func testMadeUpSceneReadsAsBuiltAndDumpsWhenAFolderIsNamed() throws {
        let scene = Self.madeUpScene()
        let raster = scene.picture.raster
        func sample(at world: F3Vec3) throws -> Flight3DSoftRaster.Sample {
            raster.sample(atPx: try XCTUnwrap(raster.project(world)).px)
        }

        let sky = raster.sample(atPx: (160, 4))
        XCTAssertEqual(sky.color, scene.palette.sky, "above the horizon nothing is drawn")
        XCTAssertEqual(sky.fragmentCount, 0)

        let own = try sample(at: MadeUp.ownship)
        XCTAssertTrue(own.drew(.ownshipSolid) && own.drew(.ghosts))
        assertColor(own.color, Self.rgb(scene.palette.ownship(.normal)), accuracy: 1.0e-3,
                    "at the fade centre there is no haze, and a ghost over its own solid changes nothing")

        var plainPicture = scene.picture
        plainPicture.frame.uniforms[Flight3DUniformSlot.aware + 2] = 0
        let plain = plainPicture.raster
        let highPx = try XCTUnwrap(raster.project(MadeUp.highGround)).px, lowPx = try XCTUnwrap(raster.project(MadeUp.lowGround)).px
        let high = raster.color(atPx: highPx), highPlain = plain.color(atPx: highPx)
        XCTAssertGreaterThan(high.r - high.g, 0.4, "the hill is above the warning height: mostly the warning colour")
        XCTAssertLessThan(highPlain.r - highPlain.g, 0.15, "and with awareness off the same pixel is ordinary high ground")
        XCTAssertTrue(raster.sample(atPx: highPx).drew(.terrain))
        XCTAssertEqual(raster.color(atPx: lowPx), plain.color(atPx: lowPx), "low ground is the same either way")
        XCTAssertTrue(raster.sample(atPx: lowPx).drew(.terrain))

        let wall = try sample(at: MadeUp.farWall)
        XCTAssertTrue(wall.drew(.airspaceVolume))
        XCTAssertEqual(wall.transmission, 1 - Double(Flight3DLimits.wallAlpha), accuracy: 1.0e-6,
                       "seen from outside, a line of sight through the box meets ONE drawn wall: the far one")

        let contact = try sample(at: MadeUp.contact)
        XCTAssertTrue(contact.drew(.trafficSolid))
        let q = (MadeUp.contact.x * MadeUp.contact.x + MadeUp.contact.y * MadeUp.contact.y).squareRoot() / MadeUp.hazeDistanceM
        assertColor(contact.color, Self.mix(Self.rgb(scene.palette.traffic), Self.rgb(scene.palette.sky), 1 - exp(-q * q)), accuracy: 1.0e-2,
                    "a solid in the open is its own colour under the haze of its distance")
        XCTAssertTrue(raster.passesDepthTest(F3Vec3(x: MadeUp.contact.x, y: MadeUp.contact.y - 50, z: MadeUp.contact.z)),
                      "nothing is in front of the first contact")

        let hidden = try sample(at: MadeUp.hiddenContact)
        XCTAssertFalse(raster.passesDepthTest(MadeUp.hiddenContact), "the hill is in front of the second contact")
        XCTAssertFalse(hidden.drew(.trafficSolid), "so its solid symbol fails the depth test")
        XCTAssertTrue(hidden.drew(.ghosts) && hidden.drew(.terrain), "and what is seen there is its ghost over the ground")
        let groundM = MadeUp.hillM(MadeUp.hiddenContact.x, MadeUp.hiddenContact.y)
        let stalk = try sample(at: F3Vec3(x: MadeUp.hiddenContact.x, y: MadeUp.hiddenContact.y, z: (MadeUp.hiddenContact.z + groundM) / 2))
        XCTAssertTrue(stalk.drew(.ribbonsOnTop) && stalk.drew(.terrain), "the line drawn on top is seen through the hill as well")

        let folder = ProcessInfo.processInfo.environment[Flight3DSoftRaster.dumpDirectoryVariable] ?? ""
        let url = try raster.dump(to: "softraster-selftest", labels: scene.labels)
        XCTAssertEqual(url == nil, folder.isEmpty, "a file is written exactly when a folder is named")
        if let url {
            XCTAssertGreaterThan(try Data(contentsOf: url).count, 10_000)
        }
    }
}
