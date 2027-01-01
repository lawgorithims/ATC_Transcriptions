import XCTest
@testable import ATCTranscribe

/// The conventions every other Flight 3D file is written against: which way is east, which way is up, in
/// what order two matrices multiply, where the screen's origin is.
///
/// None of these can be seen to be wrong by reading the code that uses them. A view matrix with the right
/// vector negated still draws a convincing picture, mirrored; a product in the other order still draws one,
/// from the wrong place. So each convention is pinned here with a point whose answer is known without the
/// code: east of a north-looking eye is on the right, the near plane is depth 0, KSFO to KLAX is 293 NM.
final class Flight3DMathTests: XCTestCase {

    private let ksfo = F3Coord(latDeg: 37.6189, lonDeg: -122.3750)
    private let klax = F3Coord(latDeg: 33.9425, lonDeg: -118.4081)

    private func ndc(_ c: F3Clip) -> F3Vec3 { F3Vec3(x: c.x / c.w, y: c.y / c.w, z: c.z / c.w) }

    // MARK: Projection

    func testPerspectiveMapsNearToZeroAndFarToOne() {
        let fov = 60.0, aspect = 1.5, near = 10.0, far = 1_000.0
        let p = Flight3DProjection.perspective(fovYDeg: fov, aspect: aspect, nearM: near, farM: far)
        let atNear = p.transform(F3Vec3(x: 0, y: 0, z: -near))
        let atFar = p.transform(F3Vec3(x: 0, y: 0, z: -far))
        XCTAssertEqual(atNear.z / atNear.w, 0, accuracy: 1e-12, "Metal depth: the near plane is 0")
        XCTAssertEqual(atFar.z / atFar.w, 1, accuracy: 1e-12, "and the far plane is 1")
        XCTAssertEqual(atNear.w, near, accuracy: 1e-12, "w is the distance in front of the eye")
        XCTAssertEqual(atFar.w, far, accuracy: 1e-9)

        let mid = ndc(p.transform(F3Vec3(x: 0, y: 0, z: -100)))
        XCTAssertTrue(mid.z > 0 && mid.z < 1, "depth grows monotonically between the planes")

        let t = tan(fov * .pi / 360)
        let corner = ndc(p.transform(F3Vec3(x: aspect * t * 50, y: t * 50, z: -50)))
        XCTAssertEqual(corner.x, 1, accuracy: 1e-12, "the right edge of the frustum is NDC x = +1")
        XCTAssertEqual(corner.y, 1, accuracy: 1e-12, "the top edge is NDC y = +1 (y up)")
    }

    func testViewLooksAlongYawAndRightIsPlusX() {
        let eye = F3Vec3(x: 0, y: 0, z: 1_000)
        let proj = Flight3DProjection.perspective(fovYDeg: 50, aspect: 1.3, nearM: 10, farM: 100_000)
        let north = proj * Flight3DProjection.view(eye: eye, yawDeg: 0, pitchDownDeg: 0)

        let ahead = north.transform(F3Vec3(x: 0, y: 5_000, z: 1_000))
        XCTAssertEqual(ahead.x, 0, accuracy: 1e-9, "a point straight ahead is on the centre line")
        XCTAssertEqual(ahead.y, 0, accuracy: 1e-9)
        XCTAssertEqual(ahead.w, 5_000, accuracy: 1e-9, "and in front of the eye by its distance")
        XCTAssertGreaterThan(north.transform(F3Vec3(x: 1_000, y: 5_000, z: 1_000)).x, 0, "east of a north-looking eye is on the right")
        XCTAssertLessThan(north.transform(F3Vec3(x: -1_000, y: 5_000, z: 1_000)).x, 0)
        XCTAssertGreaterThan(north.transform(F3Vec3(x: 0, y: 5_000, z: 2_000)).y, 0, "higher is up the screen")
        XCTAssertLessThan(north.transform(F3Vec3(x: 0, y: -5_000, z: 1_000)).w, 0, "a point behind the eye has negative w")

        let east = proj * Flight3DProjection.view(eye: eye, yawDeg: 90, pitchDownDeg: 0)
        XCTAssertEqual(east.transform(F3Vec3(x: 5_000, y: 0, z: 1_000)).x, 0, accuracy: 1e-9, "yaw is a TRUE azimuth: 90 looks east")
        XCTAssertGreaterThan(east.transform(F3Vec3(x: 5_000, y: -1_000, z: 1_000)).x, 0, "south of an east-looking eye is on the right")

        let down = proj * Flight3DProjection.view(eye: eye, yawDeg: 0, pitchDownDeg: 30)
        let onAxis = F3Vec3(x: 0, y: 1_000 * cos(30 * Double.pi / 180), z: 1_000 - 1_000 * sin(30 * Double.pi / 180))
        XCTAssertEqual(down.transform(onAxis).y, 0, accuracy: 1e-9, "pitch DOWN lowers the view axis below the horizon")
        XCTAssertGreaterThan(down.transform(F3Vec3(x: 0, y: 5_000, z: 1_000)).y, 0, "so the horizon moves up the screen")
    }

    func testViewHasNoRollAtAnyYawAndPitch() {
        var pairs = 0
        for yawStep in 0 ..< 10 {
            for pitchStep in 0 ..< 10 {
                let yaw = Double(yawStep) * 36 - 20, pitch = -85 + Double(pitchStep) * 18.5
                let v = Flight3DProjection.view(eye: F3Vec3(x: 300, y: -200, z: 1_500), yawDeg: yaw, pitchDownDeg: pitch)
                XCTAssertEqual(v.c2r0, 0, "the right vector is horizontal at yaw \(yaw), pitch \(pitch)")
                XCTAssertGreaterThan(v.c2r1, 0, "up keeps a positive z: the sky is at the top")
                XCTAssertEqual(v.c0r0 * v.c0r0 + v.c1r0 * v.c1r0, 1, accuracy: 1e-12, "and the right vector is a unit vector")
                pairs += 1
            }
        }
        XCTAssertEqual(pairs, 100)
    }

    func testMatrixProductOrderAndColumnMajorWrite() {
        var move = F3Mat4.identity
        move.c3r0 = 1; move.c3r1 = 2; move.c3r2 = 3
        var grow = F3Mat4.identity
        grow.c0r0 = 2; grow.c1r1 = 2; grow.c2r2 = 2
        let p = F3Vec3(x: 1, y: 1, z: 1)
        XCTAssertEqual((move * grow).transform(p), F3Clip(x: 3, y: 4, z: 5, w: 1), "a * b applies b first")
        XCTAssertEqual((grow * move).transform(p), F3Clip(x: 4, y: 6, z: 8, w: 1))
        XCTAssertEqual(move * F3Mat4.identity, move)
        XCTAssertEqual(F3Mat4.identity * grow, grow)

        let m = F3Mat4(c0r0: 1, c0r1: 2, c0r2: 3, c0r3: 4, c1r0: 5, c1r1: 6, c1r2: 7, c1r3: 8,
                       c2r0: 9, c2r1: 10, c2r2: 11, c2r3: 12, c3r0: 13, c3r1: 14, c3r2: 15, c3r3: 0.1)
        var out = [Float](repeating: -1, count: 48)
        m.write(into: &out, at: 16)
        XCTAssertEqual(Array(out[16 ..< 31]), (1 ... 15).map { Float($0) }, "column-major: c0r0, c0r1, c0r2, c0r3, c1r0, ...")
        XCTAssertEqual(out[31], Float(0.1), "narrowed to Float at the write and not before")
        XCTAssertTrue(out[0 ..< 16].allSatisfy { $0 == -1 } && out[32 ..< 48].allSatisfy { $0 == -1 }, "nothing outside the 16 floats is touched")
        XCTAssertEqual(m.transform(F3Vec3(x: 1, y: 0, z: 0)).x, 1 + 13, "element c<c>r<r> is row r, column c")
    }

    func testFovClampLandscapeAndPortrait() {
        XCTAssertEqual(Flight3DProjection.fovYDeg(aspect: 1.6), 40, "a wide screen is held at the lower clamp")
        XCTAssertEqual(Flight3DProjection.fovYDeg(aspect: 0.46), 75, "an upright phone at the upper clamp")
        let between = 2 * atan(tan(25 * Double.pi / 180) / 0.8) * 180 / Double.pi
        XCTAssertEqual(Flight3DProjection.fovYDeg(aspect: 0.8), between, accuracy: 1e-9)
        XCTAssertTrue(between > 40 && between < 75)
        XCTAssertEqual(Flight3DProjection.fovYDeg(aspect: 0), 75, "a view with no size yet is a normal state")
    }

    func testDepthLiftHasAFloorAndGrowsWithDistanceSquared() {
        XCTAssertEqual(Flight3DProjection.depthLiftM(distanceM: 1_000, nearM: 50, minM: 5), 5, "near the eye the floor rules")
        let far = Flight3DProjection.depthLiftM(distanceM: 150_000, nearM: 5, minM: 5)
        XCTAssertEqual(far, 2 * 150_000 * 150_000 / 16_777_216 / 5, accuracy: 1e-9)
        XCTAssertGreaterThan(far, 500, "far away with a close near plane one depth step is hundreds of metres")
        let twice = Flight3DProjection.depthLiftM(distanceM: 300_000, nearM: 5, minM: 5)
        XCTAssertEqual(twice / far, 4, accuracy: 1e-9)
    }

    // MARK: Local frame and geodesy

    func testLocalFrameRoundTripAt25_40_49N() {
        for lat in [25.0, 40.0, 49.0] {
            let frame = Flight3DLocalFrame(anchor: F3Coord(latDeg: lat, lonDeg: -100))
            for dLat in [-1.0, -0.37, 0, 0.5, 1.0] {
                for dLon in [-1.5, -0.2, 0, 0.9, 1.5] {
                    let c = F3Coord(latDeg: lat + dLat, lonDeg: -100 + dLon)
                    let w = frame.world(c, altitudeM: 1_234.5)
                    let back = frame.coord(x: w.x, y: w.y)
                    XCTAssertEqual(back.latDeg, c.latDeg, accuracy: 1e-9)
                    XCTAssertEqual(back.lonDeg, c.lonDeg, accuracy: 1e-9)
                    XCTAssertEqual(w.z, 1_234.5, "z IS the altitude")
                }
            }
        }
        // A polar anchor is a real place, so it is moved rather than trapped on, and the frame stays invertible.
        let polar = Flight3DLocalFrame(anchor: F3Coord(latDeg: 89.5, lonDeg: 20))
        XCTAssertEqual(polar.anchor, F3Coord(latDeg: 85, lonDeg: 20))
        XCTAssertEqual(Flight3DLocalFrame(anchor: F3Coord(latDeg: -90, lonDeg: 20)).anchor.latDeg, -85)
        XCTAssertGreaterThan(polar.metersPerDegreeLon, 9_000)
        let far = polar.coord(x: 5_000, y: -5_000)
        XCTAssertEqual(polar.world(far, altitudeM: 0).x, 5_000, accuracy: 1e-6)
    }

    func testLocalFrameEastIsPlusXNorthIsPlusY() {
        let frame = Flight3DLocalFrame(anchor: F3Coord(latDeg: 40, lonDeg: -105))
        XCTAssertEqual(frame.world(frame.anchor, altitudeM: 0), F3Vec3(x: 0, y: 0, z: 0), "the anchor is the origin")
        let east = frame.world(F3Coord(latDeg: 40, lonDeg: -105 + 1.0 / 60), altitudeM: 0)
        XCTAssertEqual(east.x, 111_194.9332 * cos(40 * Double.pi / 180) / 60, accuracy: 1e-6, "one arc-minute east at 40 N")
        XCTAssertEqual(east.y, 0)
        let north = frame.world(F3Coord(latDeg: 40 + 1.0 / 60, lonDeg: -105), altitudeM: 0)
        XCTAssertEqual(north.x, 0)
        XCTAssertEqual(north.y, 111_194.9332 / 60, accuracy: 1e-6, "one arc-minute north")
        XCTAssertLessThan(frame.world(F3Coord(latDeg: 39.9, lonDeg: -105.1), altitudeM: 0).x, 0)
        XCTAssertLessThan(frame.world(F3Coord(latDeg: 39.9, lonDeg: -105.1), altitudeM: 0).y, 0)
        XCTAssertEqual(frame.metersPerDegreeLon, Flight3DGeo.metersPerDegreeLat * cos(40 * Double.pi / 180), accuracy: 1e-9)

        let dateline = Flight3DLocalFrame(anchor: F3Coord(latDeg: 30, lonDeg: 179.5))
        XCTAssertEqual(dateline.world(F3Coord(latDeg: 30, lonDeg: -179.5), altitudeM: 0).x, dateline.metersPerDegreeLon,
                       accuracy: 1e-6, "one degree east across the date line is one degree, not 359 west")

        XCTAssertEqual(Flight3DLocalFrame.direction(trueDeg: 0), F3Vec3(x: 0, y: 1, z: 0), "course 0 is north, +y")
        let courseEast = Flight3DLocalFrame.direction(trueDeg: 90)
        XCTAssertEqual(courseEast.x, 1, accuracy: 1e-12)
        XCTAssertEqual(courseEast.y, 0, accuracy: 1e-12)
    }

    func testDistanceAndBearingKnownPairs() {
        XCTAssertEqual(Flight3DGeo.distanceNm(ksfo, klax), 293.3, accuracy: 0.3)
        XCTAssertEqual(Flight3DGeo.bearingDeg(from: ksfo, to: klax), 137.6, accuracy: 0.5)
        XCTAssertEqual(Flight3DGeo.distanceNm(klax, ksfo), Flight3DGeo.distanceNm(ksfo, klax), accuracy: 1e-9)
        XCTAssertEqual(Flight3DGeo.distanceNm(ksfo, ksfo), 0)

        let a = F3Coord(latDeg: 40, lonDeg: -100)
        XCTAssertEqual(Flight3DGeo.distanceNm(a, F3Coord(latDeg: 41, lonDeg: -100)), 111_194.9332 / 1_852, accuracy: 1e-6,
                       "one degree of latitude on the app's sphere is 60.04 NM, not 60")
        XCTAssertEqual(Flight3DGeo.bearingDeg(from: a, to: F3Coord(latDeg: 41, lonDeg: -100)), 0, accuracy: 1e-9)
        XCTAssertEqual(Flight3DGeo.bearingDeg(from: a, to: F3Coord(latDeg: 40, lonDeg: -99)), 90, accuracy: 0.5)
        XCTAssertEqual(Flight3DGeo.bearingDeg(from: a, to: F3Coord(latDeg: 39, lonDeg: -100)), 180, accuracy: 1e-9)
        XCTAssertEqual(Flight3DGeo.bearingDeg(from: a, to: F3Coord(latDeg: 40, lonDeg: -101)), 270, accuracy: 0.5)

        for bearing in [0.0, 37, 90, 181, 275, 359.5] {
            let b = Flight3DGeo.destination(from: a, bearingDeg: bearing, distanceNm: 25)
            XCTAssertEqual(Flight3DGeo.distanceNm(a, b), 25, accuracy: 1e-6, "destination is the inverse of distance")
            XCTAssertEqual(Flight3DGeo.wrap180(Flight3DGeo.bearingDeg(from: a, to: b) - bearing), 0, accuracy: 1e-6,
                           "and of bearing (\(bearing))")
        }
        XCTAssertEqual(Flight3DGeo.earthRadiusM, 3_440.065 * 1_852, accuracy: 1e-6, "the 2D map's sphere")
        XCTAssertEqual(Flight3DGeo.metersPerDegreeLat, Flight3DGeo.earthRadiusM * Double.pi / 180, accuracy: 1e-3)
    }

    func testWrapRanges() {
        XCTAssertEqual(Flight3DGeo.wrap180(190), -170)
        XCTAssertEqual(Flight3DGeo.wrap180(180), -180, "the range is -180..<180")
        XCTAssertEqual(Flight3DGeo.wrap180(-180), -180)
        XCTAssertEqual(Flight3DGeo.wrap180(-190), 170)
        XCTAssertEqual(Flight3DGeo.wrap180(725), 5)
        XCTAssertEqual(Flight3DGeo.wrap180(12.25), 12.25, "a value in range comes back bit for bit")
        XCTAssertEqual(Flight3DGeo.wrap360(-10), 350)
        XCTAssertEqual(Flight3DGeo.wrap360(360), 0, "the range is 0..<360")
        XCTAssertEqual(Flight3DGeo.wrap360(720.5), 0.5)
        XCTAssertEqual(Flight3DGeo.wrap360(-1e-20), 0, "a tiny negative angle must not round up to 360")
        XCTAssertEqual(Flight3DGeo.wrap360(359.75), 359.75)
    }

    func testVectorOperations() {
        let a = F3Vec3(x: 1, y: 2, z: 3), b = F3Vec3(x: -4, y: 5, z: 0.5)
        XCTAssertEqual(a + b, F3Vec3(x: -3, y: 7, z: 3.5))
        XCTAssertEqual(a - b, F3Vec3(x: 5, y: -3, z: 2.5))
        XCTAssertEqual(a.scaled(2), F3Vec3(x: 2, y: 4, z: 6))
        XCTAssertEqual(a.dot(b), -4 + 10 + 1.5)
        XCTAssertEqual(F3Vec3(x: 1, y: 0, z: 0).cross(F3Vec3(x: 0, y: 1, z: 0)), F3Vec3(x: 0, y: 0, z: 1), "right-handed: east x north = up")
        XCTAssertEqual(F3Vec3(x: 3, y: 4, z: 12).length, 13)
        XCTAssertEqual(F3Vec3(x: 0, y: 0, z: -5).normalized(), F3Vec3(x: 0, y: 0, z: -1))
        XCTAssertNil(F3Vec3(x: 0, y: 0, z: 0).normalized(), "no direction in a zero vector")
        XCTAssertNil(F3Vec3(x: 1e-10, y: 0, z: 0).normalized(), "nor in rounding noise")
        XCTAssertNotNil(F3Vec3(x: 1e-8, y: 0, z: 0).normalized())
    }

    // MARK: Viewport

    func testViewportPointTopLeftOrigin() throws {
        let vp = Flight3DViewport(widthPt: 400, heightPt: 300, scale: 2, topInsetPt: 96, bottomInsetPt: 150)
        let topLeft = try XCTUnwrap(vp.point(F3Clip(x: -1, y: 1, z: 0.5, w: 1)))
        XCTAssertEqual(topLeft.xPt, 0)
        XCTAssertEqual(topLeft.yPt, 0, "NDC y = +1 is the TOP of the view: view points run down")
        let bottomRight = try XCTUnwrap(vp.point(F3Clip(x: 1, y: -1, z: 0.5, w: 1)))
        XCTAssertEqual(bottomRight.xPt, 400)
        XCTAssertEqual(bottomRight.yPt, 300)
        let centre = try XCTUnwrap(vp.point(F3Clip(x: 0, y: 0, z: 1, w: 2)))
        XCTAssertEqual(centre.xPt, 200)
        XCTAssertEqual(centre.yPt, 150)
        let divided = try XCTUnwrap(vp.point(F3Clip(x: 1, y: 1, z: 1, w: 2)))
        XCTAssertEqual(divided.xPt, 300, "the divide by w happens here")
        XCTAssertEqual(divided.yPt, 75)

        XCTAssertNil(vp.point(F3Clip(x: 0, y: 0, z: 0, w: 0)), "at the eye")
        XCTAssertNil(vp.point(F3Clip(x: 0, y: 0, z: 0.5, w: -3)), "behind the eye")
        XCTAssertNil(vp.point(F3Clip(x: 0, y: 0, z: -0.1, w: 1)), "nearer than the near plane")
        XCTAssertNil(vp.point(F3Clip(x: 0, y: 0, z: 1.1, w: 1)), "beyond the far plane")
        XCTAssertNil(vp.point(F3Clip(x: 0, y: 0, z: .nan, w: 1)), "a NaN is refused, not passed on")
        XCTAssertNil(vp.point(F3Clip(x: 0, y: 0, z: 0.5, w: .nan)))

        XCTAssertEqual(vp.widthPx, 800)
        XCTAssertEqual(vp.heightPx, 600)
        XCTAssertEqual(vp.aspect, 400.0 / 300.0)
        XCTAssertEqual(vp.bandHeightPt, 54, "the band between the insets")
        var covered = vp
        covered.topInsetPt = 280
        XCTAssertEqual(covered.bandHeightPt, 1, "never under 1 pt, however much chrome there is")

        let empty = Flight3DViewport(widthPt: 0, heightPt: 0, scale: 2, topInsetPt: 0, bottomInsetPt: 0)
        XCTAssertEqual(empty.widthPx, 1, "a view with no size yet still names a drawable of at least one pixel")
        XCTAssertEqual(empty.heightPx, 1)
        XCTAssertTrue(empty.aspect.isFinite)
        XCTAssertEqual(Flight3DViewport(widthPt: 393.4, heightPt: 852, scale: 3, topInsetPt: 0, bottomInsetPt: 0).widthPx, 1_180,
                       "pixels are rounded, not truncated")
    }

    // MARK: Frame

    func testFrameReservesEveryArrayToItsCapOnce() {
        let frame = Flight3DFrame()
        XCTAssertEqual(frame.uniforms.count, 128, "two blocks of 64 floats, present from the start")
        XCTAssertTrue(frame.uniforms.allSatisfy { $0 == 0 })
        XCTAssertEqual(Flight3DLimits.uniformBlockFloats * 4, 256, "a block is 256 bytes: the clip block's buffer offset")
        XCTAssertTrue(frame.batches.isEmpty && frame.dynamicVertices.isEmpty && frame.dynamicIndices.isEmpty)
        XCTAssertGreaterThanOrEqual(frame.batches.capacity, Flight3DLimits.maxBatches)
        XCTAssertGreaterThanOrEqual(frame.dynamicVertices.capacity, Flight3DLimits.maxDynamicVertices * Flight3DLimits.vertexFloats)
        XCTAssertGreaterThanOrEqual(frame.dynamicIndices.capacity, Flight3DLimits.maxDynamicIndices)
        XCTAssertEqual(frame.stats, .idle)
        XCTAssertEqual(frame.viewProjection, .identity)
    }

    func testLimitsThatMustAgreeWithEachOther() {
        XCTAssertEqual(Flight3DLimits.vertexBytes, Flight3DLimits.vertexFloats * MemoryLayout<Float>.size)
        XCTAssertEqual(Flight3DLimits.maxTerrainCells, 2 * Flight3DLimits.terrainHalfRows * 2 * Flight3DLimits.terrainMaxHalfCols)
        XCTAssertEqual(Flight3DLimits.maxTerrainVertices, 4 * Flight3DLimits.maxTerrainCells)
        XCTAssertEqual(Flight3DLimits.maxTerrainIndices, 6 * Flight3DLimits.maxTerrainCells)
        XCTAssertEqual(Flight3DLimits.maxRimPoints, Flight3DLimits.maxRibbonSegments, "one rim point is one ribbon segment")
        XCTAssertGreaterThanOrEqual(Flight3DLimits.maxDynamicVertices, 8 * Flight3DLimits.maxRibbonSegments,
                                    "the dynamic arrays hold the whole ribbon budget")
        XCTAssertGreaterThanOrEqual(Flight3DLimits.maxDynamicIndices, 18 * Flight3DLimits.maxRibbonSegments)
        XCTAssertEqual(Flight3DLimits.hazeDistanceNm, 0.75 * Flight3DLimits.fadeRingEndNm, accuracy: 1e-12)
        XCTAssertEqual(Flight3DUniformSlot.used, Flight3DUniformSlot.warningColor + 4)
        XCTAssertLessThanOrEqual(Flight3DUniformSlot.used, Flight3DLimits.uniformBlockFloats)
        XCTAssertEqual(Flight3DLimits.rangeStepsNm, [5, 10, 20])
    }

    func testColorHexScaleAndAlpha() {
        let c = Flight3DColor(hex: 0xFF9500, alpha: 0.5)
        XCTAssertEqual(c.r, 1)
        XCTAssertEqual(c.g, Float(0x95) / 255)
        XCTAssertEqual(c.b, 0)
        XCTAssertEqual(c.a, 0.5)
        XCTAssertEqual(c.withAlpha(0.25), Flight3DColor(r: c.r, g: c.g, b: c.b, a: 0.25))
        let bright = Flight3DColor(r: 0.5, g: 0.9, b: 0.2, a: 0.4).scaled(1.2)
        XCTAssertEqual(bright.r, 0.6, accuracy: 1e-6)
        XCTAssertEqual(bright.g, 1, "scaling clamps at 1")
        XCTAssertEqual(bright.a, 0.4, "and leaves alpha alone")
        XCTAssertEqual(Flight3DColor(r: 0.5, g: 0.5, b: 0.5, a: 1).scaled(-1), Flight3DColor(r: 0, g: 0, b: 0, a: 1))
    }

    func testMeshCountsVerticesAndLabelKindsRankByPriority() {
        XCTAssertEqual(Flight3DMesh.empty.vertexCount, 0)
        XCTAssertEqual(Flight3DMesh(vertices: [Float](repeating: 0, count: 24), indices: [0, 1, 2]).vertexCount, 3)
        let kinds: [Flight3DLabelKind] = [.ownshipState, .ownEcho, .traffic, .trafficOld, .airspaceSafety, .airspace, .rangeRing]
        XCTAssertEqual(kinds.map(\.rawValue), Array(0 ... 6), "rawValue is the priority, lower first")
        XCTAssertEqual(kinds.filter(\.isCritical), [.ownshipState, .ownEcho, .traffic, .trafficOld, .airspaceSafety])
    }

    // MARK: The two polygon functions the terrain package builds on

    func testPolygonSignedAreaIsPositiveCounterClockwise() {
        let square = [F3Point2(x: 0, y: 0), F3Point2(x: 10, y: 0), F3Point2(x: 10, y: 10), F3Point2(x: 0, y: 10)]
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(square), 100, "x east, y north: counter-clockwise is positive")
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(square.reversed()), -100)
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(square + [square[0]]), 100, "a closing duplicate adds nothing")
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(Array(square.prefix(2))), 0)
        let far = square.map { F3Point2(x: $0.x + 95_000.123, y: $0.y - 87_000.456) }
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(far), 100, accuracy: 1e-6, "a small ring far from the anchor keeps its area")
    }

    func testPolygonContainsIsEvenOddAndCountsEdges() {
        // An L: the notch at the top right is outside.
        let ell = [F3Point2(x: 0, y: 0), F3Point2(x: 10, y: 0), F3Point2(x: 10, y: 4), F3Point2(x: 4, y: 4),
                   F3Point2(x: 4, y: 10), F3Point2(x: 0, y: 10)]
        for ring in [ell, ell.reversed(), ell + [ell[0]]] {
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 2, y: 2), ring: ring))
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 2, y: 8), ring: ring))
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 8, y: 2), ring: ring))
            XCTAssertFalse(Flight3DPolygon.contains(F3Point2(x: 8, y: 8), ring: ring), "the notch")
            XCTAssertFalse(Flight3DPolygon.contains(F3Point2(x: -1, y: 5), ring: ring))
            XCTAssertFalse(Flight3DPolygon.contains(F3Point2(x: 11, y: 2), ring: ring))
            XCTAssertFalse(Flight3DPolygon.contains(F3Point2(x: 5, y: -0.001), ring: ring))
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 10, y: 2), ring: ring), "on the east edge")
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 5, y: 0), ring: ring), "on the south edge")
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 7, y: 4), ring: ring), "on the notch's edge")
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 4, y: 4), ring: ring), "on the reflex vertex")
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 0, y: 0), ring: ring), "on a corner")
            XCTAssertTrue(Flight3DPolygon.contains(F3Point2(x: 2, y: 4), ring: ring), "level with a vertex, inside")
            XCTAssertFalse(Flight3DPolygon.contains(F3Point2(x: -2, y: 4), ring: ring), "level with a vertex, outside")
            XCTAssertFalse(Flight3DPolygon.contains(F3Point2(x: -2, y: 10), ring: ring), "level with the top edge, outside")
        }
        XCTAssertFalse(Flight3DPolygon.contains(F3Point2(x: 0, y: 0), ring: [F3Point2(x: 0, y: 0), F3Point2(x: 1, y: 1)]),
                       "fewer than three points contain nothing")
    }

    // MARK: Test support against the bundled data

    func testSupportReadsTheBundledGridLikeTheApp() throws {
        let header = try Flight3DTestSupport.gridHeader()
        XCTAssertEqual(header, Flight3DTestSupport.bundledGrid, "the constants synthetic scenes use are the real header")
        let summit = try XCTUnwrap(Flight3DTestSupport.bundledCellM(at: Flight3DTestSupport.rainier))
        XCTAssertTrue(summit > 4_200 && summit < 4_450, "Mount Rainier's summit cell is about 4,390 m, got \(summit)")
        XCTAssertEqual(summit, try rawGridValue(row: 188, col: 194, header: header),
                       "the reader and a plain read of the file agree on the cell that holds the summit")
        XCTAssertEqual(try Flight3DTestSupport.bundledCellM(at: F3Coord(latDeg: 36.0, lonDeg: -124.5)), 0,
                       "open ocean inside the grid is clamped to 0, not no-data")

        // A block that hangs over the grid's north-west corner: outside is no-data, inside is the file.
        let plan = Flight3DTerrainPlan(anchor: F3Coord(latDeg: 50, lonDeg: -125), cornerRow: 0, cornerCol: 0, halfRows: 2,
                                       halfCols: 2, readRowStart: -3, readColStart: -3, readRows: 6, readCols: 6)
        let window = try Flight3DTestSupport.terrainWindow(plan: plan)
        XCTAssertEqual(window.heightsM.count, 36)
        XCTAssertEqual(window.rowStart, -3)
        XCTAssertEqual(window.cellsPerDegree, 60)
        for r in 0 ..< 6 {
            for c in 0 ..< 6 where r < 3 || c < 3 {
                XCTAssertEqual(window.heightsM[r * 6 + c], Flight3DTerrainWindow.noData, "row \(r - 3), col \(c - 3) is outside the grid")
            }
        }
        XCTAssertEqual(Double(window.heightsM[4 * 6 + 5]), try rawGridValue(row: 1, col: 2, header: header),
                       "window row 4, column 5 is global cell (1, 2)")

        let synthetic = Flight3DTestSupport.syntheticWindow(plan: plan) { row, col in row < 0 ? nil : Double(row * 100 + col) + 0.4 }
        XCTAssertEqual(synthetic.heightsM[0], Flight3DTerrainWindow.noData)
        XCTAssertEqual(synthetic.heightsM[4 * 6 + 5], 102, "global row 1, column 2, rounded to whole metres")
    }

    /// One cell read straight from the file, with none of the helper's block arithmetic.
    private func rawGridValue(row: Int, col: Int, header: Flight3DTestSupport.GridHeader) throws -> Double {
        let ios = try XCTUnwrap(Flight3DTestSupport.repoIOSDir())
        let url = ios.appendingPathComponent("ATCTranscribe/Resources/terrain/terrain_conus.bin")
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let at = data.startIndex + (row * header.cols + col) * 2
        return Double(Int16(bitPattern: UInt16(data[at]) | UInt16(data[at + 1]) << 8))
    }

    func testSupportDecodesTheBundledAirspaceLikeTheApp() throws {
        let all = try Flight3DTestSupport.allAirspace()
        XCTAssertEqual(all.count, 2_835, "features of the bundled table")
        XCTAssertEqual(all.reduce(0) { $0 + $1.rings.count }, 2_839, "rings")
        XCTAssertEqual(all.filter { $0.rings.count > 1 }.count, 4, "features with holes")
        XCTAssertEqual(all.first?.id, "as-0")
        XCTAssertEqual(all.last?.id, "as-2834", "ids are indices in the file")
        XCTAssertEqual(all.filter { if case .agl = $0.floor { return true } else { return false } }.count, 464,
                       "floors given above ground replace the sea-level figure")
        XCTAssertEqual(all.filter { $0.floor == .surface }.count, 1_268)
        XCTAssertEqual(all.filter { if case .agl = $0.ceiling { return true } else { return false } }.count, 18)
        XCTAssertEqual(all.filter { $0.ceiling == .unlimited }.count, 161)
        XCTAssertEqual(all.filter { $0.ceiling == .missing }.count, 15, "a ceiling of 0 with no AGL figure states no ceiling")
        XCTAssertFalse(all.contains { $0.ceiling == .surface }, "and is never drawn as a ceiling at the surface")
        XCTAssertFalse(all.contains { $0.isLive || $0.isUpcoming })
        XCTAssertEqual(all.filter { $0.cls == .tfr }.count, 8)
        XCTAssertTrue(all.filter { $0.cls == .tfr }.allSatisfy { $0.name.hasSuffix(" (standing)") })

        let atlanta = try XCTUnwrap(all.first)
        XCTAssertEqual(atlanta.name, "ATLANTA CLASS B")
        XCTAssertEqual(atlanta.cls, .b)
        XCTAssertEqual(atlanta.floor, .surface)
        XCTAssertEqual(atlanta.ceiling, .msl(ft: 12_500))
        XCTAssertEqual(atlanta.limitsText, "125/SFC", "ceiling over floor, in the 2D map's altitude text")

        XCTAssertEqual(Flight3DTestSupport.limit(ft: nil, agl: false), .missing)
        XCTAssertEqual(Flight3DTestSupport.limit(ft: 0, agl: true), .surface)
        XCTAssertEqual(Flight3DTestSupport.limit(ft: 99_999, agl: nil), .unlimited)
        XCTAssertEqual(Flight3DTestSupport.limit(ft: 400, agl: nil), .unknownReference(ft: 400), "a nil flag is never taken as sea level")
        XCTAssertEqual(Flight3DTestSupport.limit(ft: 2_500, agl: true), .agl(ft: 2_500))
        XCTAssertEqual(Flight3DTestSupport.limit(ft: 2_500, agl: false), .msl(ft: 2_500))
        XCTAssertEqual([nil, 99_999, 0, 18_000, 4_500].map { Flight3DTestSupport.altText($0) }, ["--", "UNL", "SFC", "FL180", "45"])
        XCTAssertEqual(Flight3DTestSupport.altText(2_500, agl: true), "25 AGL")

        let nearLax = try Flight3DTestSupport.airspace(near: Flight3DTestSupport.klax, radiusNm: Flight3DLimits.airspaceRadiusNm)
        XCTAssertEqual(nearLax.count, 51, "volumes whose box meets the 40 NM box about KLAX in today's table")
        XCTAssertEqual(try Flight3DTestSupport.airspace(near: Flight3DTestSupport.kjfk, radiusNm: Flight3DLimits.airspaceRadiusNm).count, 39)
        XCTAssertTrue(nearLax.contains { $0.cls == .b && $0.name.contains("LOS ANGELES") })
        XCTAssertFalse(nearLax.contains { $0.name.contains("ATLANTA") })
    }

    // MARK: Release-only: the guards behind the asserts

    #if !DEBUG
    /// In a debug build each of these inputs stops at its assert, which is the point of the assert. In a
    /// release build the guard beside it must answer the documented fallback and never trap.
    func testReleaseFallbacksNeverTrap() {
        XCTAssertEqual(Flight3DProjection.perspective(fovYDeg: 60, aspect: 0, nearM: 10, farM: 100), .identity)
        XCTAssertEqual(Flight3DProjection.perspective(fovYDeg: 60, aspect: 1, nearM: 100, farM: 10), .identity)
        XCTAssertEqual(Flight3DProjection.perspective(fovYDeg: 0.5, aspect: 1, nearM: 1, farM: 10), .identity)
        XCTAssertEqual(Flight3DProjection.view(eye: F3Vec3(x: .nan, y: 0, z: 0), yawDeg: 0, pitchDownDeg: 0), .identity)
        let steep = Flight3DProjection.view(eye: F3Vec3(x: 0, y: 0, z: 0), yawDeg: 0, pitchDownDeg: 120)
        XCTAssertEqual(steep, Flight3DProjection.view(eye: F3Vec3(x: 0, y: 0, z: 0), yawDeg: 0, pitchDownDeg: 89), "pitch is clamped")
        XCTAssertEqual(Flight3DProjection.depthLiftM(distanceM: 100, nearM: 0, minM: 5), 5)
        var short = [Float](repeating: 7, count: 10)
        F3Mat4.identity.write(into: &short, at: 0)
        XCTAssertTrue(short.allSatisfy { $0 == 7 }, "a short array is left untouched")
        let bad = F3Coord(latDeg: .nan, lonDeg: 0), ok = F3Coord(latDeg: 40, lonDeg: -100)
        XCTAssertEqual(Flight3DGeo.distanceNm(bad, ok), .infinity)
        XCTAssertEqual(Flight3DGeo.bearingDeg(from: bad, to: ok), 0)
        XCTAssertEqual(Flight3DGeo.destination(from: ok, bearingDeg: .nan, distanceNm: 5), ok)
        XCTAssertEqual(Flight3DGeo.wrap180(.infinity), 0)
        XCTAssertEqual(Flight3DGeo.wrap360(.nan), 0)
        let frame = Flight3DLocalFrame(anchor: F3Coord(latDeg: 90, lonDeg: .nan))
        XCTAssertEqual(frame.anchor, F3Coord(latDeg: 85, lonDeg: 0))
        XCTAssertGreaterThan(frame.metersPerDegreeLon, 0)
        XCTAssertEqual(frame.world(bad, altitudeM: 12), F3Vec3(x: 0, y: 0, z: 12))
        XCTAssertEqual(frame.coord(x: .nan, y: 0), frame.anchor)
        XCTAssertFalse(Flight3DPolygon.contains(F3Point2(x: .nan, y: 0), ring: [F3Point2(x: 0, y: 0), F3Point2(x: 1, y: 0), F3Point2(x: 0, y: 1)]))
        XCTAssertEqual(Flight3DWording.trafficLabel(name: nil, id: "a1b2c3", form: .pole, altitudeTag: nil, verticalRateFpm: nil, ageS: .nan), "a1b2c3")
        let inverted = Flight3DViewport(widthPt: -10, heightPt: 10, scale: 1, topInsetPt: 0, bottomInsetPt: 0)
        XCTAssertNil(inverted.point(F3Clip(x: 0, y: 0, z: 1, w: 2)), "a view with a negative size places nothing")
        XCTAssertEqual(Flight3DPolygon.signedAreaM2([F3Point2(x: 0, y: 0), F3Point2(x: .nan, y: 0), F3Point2(x: 0, y: 1)]), 0)
    }
    #endif
}
