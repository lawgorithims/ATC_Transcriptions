import XCTest
@testable import ATCTranscribe

/// The pilot's own aircraft and the camera that follows it.
///
/// Ownship: the drawn position follows the 2D map's smoother (bounded extrapolation, exponential ease, snap on
/// a jump); the altitude is the receiver's, eased and never projected ahead, lifted or clamped; the ground
/// state needs a vouched-for low speed AND a small height over the drawn surface; there is no heading before
/// a usable course, and then the glyph has no nose; bank is an estimate with a sign, a bound and gates.
///
/// Camera: the aircraft and the horizon sit at fixed fractions of the VISIBLE BAND between the insets; the
/// view is track-up and turns the short way; a drag orbits within 8 to 80 degrees and returns by itself; the
/// eye is raised over terrain while the aircraft stays where it is, in the world and on the screen.
///
/// Every scene is synthetic and the clock is a number, so a failure repeats.
final class Flight3DOwnshipCameraTests: XCTestCase {

    // MARK: Fixtures

    private static let grid = Flight3DTestSupport.bundledGrid
    private static let home = F3Coord(latDeg: 40.0, lonDeg: -105.0)
    private static let plan = Flight3DTerrainPlan.make(centre: home, latMaxDeg: grid.latMaxDeg, lonMinDeg: grid.lonMinDeg,
                                                       cellsPerDegree: grid.cellsPerDegree)
    /// Level ground at 500 m everywhere in the block.
    private static let flat = surface { _, _ in 500 }
    /// A plateau at 3,000 m: higher than any eye the camera would place over a low aircraft.
    private static let plateau = surface { _, _ in 3_000 }
    /// Ground that differs from cell to cell, 0 to 2,400 m.
    private static let rough = surface { row, col in Double((row * 5 + col * 11) % 13) * 200 }

    private static func surface(_ height: (_ row: Int, _ col: Int) -> Double?) -> Flight3DTerrainSurface {
        Flight3DTerrainBuilder.surface(window: Flight3DTestSupport.syntheticWindow(plan: plan, grid: grid, height: height),
                                       plan: plan)
    }

    private var home: F3Coord { Self.home }
    private let mPerNm = Flight3DGeo.metersPerNm

    private func point(_ nm: Double, bearing: Double, from: F3Coord = Flight3DOwnshipCameraTests.home) -> F3Coord {
        Flight3DGeo.destination(from: from, bearingDeg: bearing, distanceNm: nm)
    }

    private func metres(_ a: F3Coord, _ b: F3Coord) -> Double { Flight3DGeo.distanceNm(a, b) * mPerNm }

    /// One receiver sample: at home, 2,000 m, tracking east at 120 kt, unless said otherwise.
    private func sample(at position: F3Coord? = Flight3DOwnshipCameraTests.home, altitudeM: Double? = 2_000, old: Bool = false,
                        track: Double? = 90, speed: Double? = 120, fixAtS: TimeInterval? = nil,
                        lastKnown: Bool = false) -> Flight3DOwnshipInput {
        Flight3DOwnshipInput(position: position, altitudeMSLm: altitudeM, altitudeIsOld: old, trackDeg: track,
                             groundSpeedKt: speed, fixAtS: fixAtS, isLastKnown: lastKnown, integrity: .normal,
                             receiver: .device, awareness: nil, awarenessMissing: .altitudeUntrusted)
    }

    private func pose(_ filter: inout Flight3DOwnshipFilter, at nowS: TimeInterval,
                      surface: Flight3DTerrainSurface = Flight3DOwnshipCameraTests.flat,
                      file: StaticString = #filePath, line: UInt = #line) throws -> Flight3DOwnshipPose {
        try XCTUnwrap(filter.pose(nowS: nowS, frame: surface.frame, surface: surface), file: file, line: line)
    }

    /// One sample at `nowS`, then a frame every 0.1 s for `forS` seconds. Returns the last pose, by which
    /// every eased value has arrived.
    private func fly(_ filter: inout Flight3DOwnshipFilter, _ input: Flight3DOwnshipInput, at nowS: TimeInterval,
                     forS: Double = 5, surface: Flight3DTerrainSurface = Flight3DOwnshipCameraTests.flat,
                     file: StaticString = #filePath, line: UInt = #line) throws -> Flight3DOwnshipPose {
        filter.ingest(input, nowS: nowS)
        var last = try pose(&filter, at: nowS, surface: surface, file: file, line: line)
        for tick in 1 ..< max(Int((forS * 10).rounded()), 1) {
            last = try pose(&filter, at: nowS + 0.1 * Double(tick), surface: surface, file: file, line: line)
        }
        return last
    }

    /// A turn: one fix a second for `seconds`, the track changing by `ratePerS`, a frame every 0.1 s.
    /// Returns the bank of every frame.
    private func turn(_ filter: inout Flight3DOwnshipFilter, from startS: TimeInterval, seconds: Int, track: Double,
                      ratePerS: Double, speed: Double?, lastKnown: Bool = false) throws -> [Double] {
        var banks: [Double] = []
        for second in 0 ..< seconds {
            let fixS = startS + Double(second)
            filter.ingest(sample(track: Flight3DGeo.wrap360(track + ratePerS * Double(second)), speed: speed, fixAtS: fixS,
                                 lastKnown: lastKnown), nowS: fixS)
            for tick in 0 ..< 10 { banks.append(try pose(&filter, at: fixS + 0.1 * Double(tick)).bankDeg) }
        }
        return banks
    }

    /// The bank of a coordinated turn, degrees: atan(V x rate / g).
    private func coordinatedBankDeg(speedKt: Double, ratePerS: Double) -> Double {
        atan(speedKt * mPerNm / 3_600 * (ratePerS * .pi / 180) / 9.80665) * 180 / .pi
    }

    // MARK: Ownship position

    func testExtrapolationBoundedAtTwoSecondsAndFifteenKnots() throws {
        let capM = 120.0 * 2 / 3_600 * mPerNm            // two seconds at 120 kt
        var filter = Flight3DOwnshipFilter()
        filter.ingest(sample(track: 90, speed: 120), nowS: 100)
        XCTAssertEqual(try pose(&filter, at: 100).coord, home, "the first pose is the fix")
        var lastM = 0.0
        for tick in 1 ... 200 {
            let nowS = 100 + 0.05 * Double(tick)
            let ahead = filter.coordinate(nowS: nowS)
            let drawn = try pose(&filter, at: nowS).coord
            XCTAssertEqual(ahead, drawn, "coordinate(nowS:) is the pose's position, without storing it")
            let alongM = metres(home, drawn)
            XCTAssertGreaterThanOrEqual(alongM, lastM - 1.0e-6, "carried forward only")
            XCTAssertLessThanOrEqual(alongM, capM + 0.01, "never further than two seconds of flight (t = \(nowS))")
            if alongM > 1 { XCTAssertEqual(Flight3DGeo.bearingDeg(from: home, to: drawn), 90, accuracy: 0.05, "along the track") }
            if tick == 20 { XCTAssertTrue(filter.isAnimating(nowS: nowS), "still being carried along its track") }
            lastM = alongM
        }
        XCTAssertEqual(lastM, capM, accuracy: 0.2, "it stops where two seconds of flight end")
        XCTAssertFalse(filter.isAnimating(nowS: 110), "and then rests")

        // Under 15 kt, with no track, or from a last-known position, the fix is not carried at all.
        let still: [(String, Flight3DOwnshipInput)] = [
            ("14.9 kt", sample(speed: 14.9)), ("no speed", sample(speed: nil)), ("no track", sample(track: nil)),
            ("last known", sample(lastKnown: true)),
        ]
        for (what, input) in still {
            var parked = Flight3DOwnshipFilter()
            XCTAssertEqual(try fly(&parked, input, at: 100, forS: 10).coord, home, "\(what): drawn at the fix")
            XCTAssertFalse(parked.isAnimating(nowS: 101))
        }
        var slow = Flight3DOwnshipFilter()
        let crept = try fly(&slow, sample(speed: 15), at: 100, forS: 10).coord
        XCTAssertEqual(metres(home, crept), 15.0 * 2 / 3_600 * mPerNm, accuracy: 0.2, "15 kt is carried")
    }

    func testSnapQuarterMile() throws {
        var filter = Flight3DOwnshipFilter()
        XCTAssertNil(filter.pose(nowS: 99, frame: Self.flat.frame, surface: Self.flat), "no position yet: no pose")
        XCTAssertNil(filter.coordinate(nowS: 99))
        filter.ingest(sample(speed: 0), nowS: 100)
        _ = try pose(&filter, at: 100)
        _ = try pose(&filter, at: 101)

        // Under a quarter mile: a correction, closed gradually.
        let near = point(0.249, bearing: 45)
        filter.ingest(sample(at: near, speed: 0), nowS: 101)
        let eased = try pose(&filter, at: 101.05).coord
        XCTAssertGreaterThan(metres(home, eased), 10, "it has started toward the new fix")
        XCTAssertGreaterThan(metres(eased, near), 0.2 * mPerNm, "and is nowhere near it yet")
        XCTAssertTrue(filter.isAnimating(nowS: 101.05))
        XCTAssertEqual(try fly(&filter, sample(at: near, speed: 0), at: 102, forS: 10).coord, near)

        // A quarter mile or more: a different place, taken at once.
        let far = point(0.251, bearing: 200, from: near)
        filter.ingest(sample(at: far, speed: 0), nowS: 112)
        XCTAssertEqual(try pose(&filter, at: 112.05).coord, far)
        XCTAssertFalse(filter.isAnimating(nowS: 112.05))
    }

    func testEaseIsExponentialAndRestartsOnlyOnNewPosition() throws {
        let corrected = point(30 / mPerNm, bearing: 90)
        for stepS in [0.02, 0.1, 0.3] {
            var filter = Flight3DOwnshipFilter()
            filter.ingest(sample(speed: 0), nowS: 100)
            _ = try pose(&filter, at: 100)
            _ = try pose(&filter, at: 101)
            filter.ingest(sample(at: corrected, speed: 0), nowS: 101)
            var drawn = home
            let steps = Int((0.6 / stepS).rounded())
            for step in 1 ... steps {
                // The app re-sends the fix with every unrelated change; that is not a new position.
                if step == steps / 2 { filter.ingest(sample(at: corrected, altitudeM: 2_010, speed: 0), nowS: 101 + stepS * Double(step)) }
                drawn = try pose(&filter, at: 101 + stepS * Double(step)).coord
            }
            XCTAssertEqual(metres(drawn, corrected), 30 * exp(-1), accuracy: 0.2,
                           "a 30 m correction leaves 11.0 m after one time constant, at any frame rate (step \(stepS) s)")
        }

        // Re-sending the same position must not restart the fix's clock: that would pull the aircraft back to
        // the fix twice a second and let it be carried for more than two seconds in all.
        var moving = Flight3DOwnshipFilter()
        moving.ingest(sample(speed: 120), nowS: 100)
        var lastM = 0.0
        for tick in 0 ... 200 {
            let nowS = 100 + 0.05 * Double(tick)
            if tick > 0 && tick % 10 == 0 { moving.ingest(sample(speed: 120), nowS: nowS) }
            let alongM = metres(home, try pose(&moving, at: nowS).coord)
            XCTAssertGreaterThanOrEqual(alongM, lastM - 1.0e-6, "the drawn point is not pulled back (t = \(nowS))")
            lastM = alongM
        }
        XCTAssertEqual(lastM, 120.0 * 2 / 3_600 * mPerNm, accuracy: 0.2, "two seconds of flight from the first arrival, no more")
    }

    // MARK: Ownship altitude and ground

    func testAltitudeNeverExtrapolatedAndNeverClamped() throws {
        var under = Flight3DOwnshipFilter()
        under.ingest(sample(altitudeM: 300, speed: 100), nowS: 100)
        let low = try pose(&under, at: 100)
        XCTAssertEqual(low.position.z, 300, "drawn at its true altitude, under the drawn surface")
        XCTAssertEqual(low.altitudeM, 300)
        XCTAssertEqual(try XCTUnwrap(low.surfaceM), 500, accuracy: 1.0e-6)
        XCTAssertEqual(low.vertical, .belowModel)

        // A climb of 1,800 ft/min, then the samples stop: the drawn altitude closes on the last one and stays.
        var climbing = Flight3DOwnshipFilter()
        climbing.ingest(sample(altitudeM: 1_000), nowS: 100)
        _ = try pose(&climbing, at: 100)
        _ = try pose(&climbing, at: 101)
        climbing.ingest(sample(altitudeM: 1_030), nowS: 101)
        var lastM = 1_000.0
        for tick in 1 ... 180 {
            let nowS = 101 + 0.05 * Double(tick)
            let drawn = try pose(&climbing, at: nowS)
            XCTAssertEqual(drawn.position.z, drawn.altitudeM)
            XCTAssertGreaterThanOrEqual(drawn.position.z, lastM)
            XCTAssertLessThanOrEqual(drawn.position.z, 1_030, "never past the sample: no climb rate is applied (t = \(nowS))")
            if tick == 12 { XCTAssertEqual(1_030 - drawn.position.z, 30 * exp(-1), accuracy: 0.2, "eased with a 0.6 s constant") }
            lastM = drawn.position.z
        }
        XCTAssertEqual(lastM, 1_030)
        XCTAssertFalse(climbing.isAnimating(nowS: 110))

        // A descent through the drawn surface is followed all the way: nothing holds the aircraft on top of it.
        var descending = Flight3DOwnshipFilter()
        _ = try fly(&descending, sample(altitudeM: 520, speed: 100), at: 100)
        descending.ingest(sample(altitudeM: 480, speed: 100), nowS: 105)
        var crossed = false
        for tick in 0 ... 100 {
            let drawn = try pose(&descending, at: 105 + 0.05 * Double(tick))
            XCTAssertGreaterThanOrEqual(drawn.position.z, 480)
            if drawn.position.z < 500 {
                crossed = true
                XCTAssertEqual(drawn.vertical, .belowModel)
            }
        }
        XCTAssertTrue(crossed)
        XCTAssertEqual(try pose(&descending, at: 111).position.z, 480)

        // More than 150 m apart is a different altitude, not a correction: taken at once.
        var jumped = Flight3DOwnshipFilter()
        _ = try fly(&jumped, sample(altitudeM: 1_000), at: 100)
        jumped.ingest(sample(altitudeM: 1_300), nowS: 105)
        XCTAssertEqual(try pose(&jumped, at: 105).position.z, 1_300)
    }

    func testVerticalStatesAndOrder() throws {
        let rough = Self.rough
        let offBlock = point(150, bearing: 90)

        var none = Flight3DOwnshipFilter()
        let noAltitude = try fly(&none, sample(altitudeM: nil, speed: 5), at: 100)
        XCTAssertEqual(noAltitude.vertical, .noAltitude)
        XCTAssertNil(noAltitude.altitudeM)
        XCTAssertEqual(noAltitude.position.z, try XCTUnwrap(noAltitude.surfaceM), "with no altitude it is drawn on the surface")
        XCTAssertEqual(try XCTUnwrap(noAltitude.surfaceM), 500, accuracy: 1.0e-6)

        var lost = Flight3DOwnshipFilter()
        let noAltitudeOffBlock = try fly(&lost, sample(at: offBlock, altitudeM: nil), at: 100, surface: rough)
        XCTAssertEqual(noAltitudeOffBlock.vertical, .noAltitude)
        XCTAssertNil(noAltitudeOffBlock.surfaceM)
        XCTAssertEqual(noAltitudeOffBlock.position.z, rough.lowestM, "off the block: on the block's lowest ground")

        // Slow and within reach of the surface, but UNDER it: below the model wins over on the ground.
        var sunk = Flight3DOwnshipFilter()
        let below = try fly(&sunk, sample(altitudeM: 490, speed: 5), at: 100)
        XCTAssertEqual(below.vertical, .belowModel)
        XCTAssertTrue(below.onGround, "the ground state itself still holds; it is the tag that says below the model")
        XCTAssertEqual(below.position.z, 490)

        var parked = Flight3DOwnshipFilter()
        let ground = try fly(&parked, sample(altitudeM: 510, speed: 5), at: 100)
        XCTAssertEqual(ground.vertical, .onGround)
        XCTAssertTrue(ground.onGround)
        XCTAssertEqual(ground.position.z, 510, "on the ground it is still drawn at its own altitude, not on the surface")

        var flying = Flight3DOwnshipFilter()
        let air = try fly(&flying, sample(altitudeM: 2_000, speed: 120), at: 100)
        XCTAssertEqual(air.vertical, .airborne)
        XCTAssertFalse(air.onGround)

        // No surface under the aircraft: nothing to be below or on.
        var away = Flight3DOwnshipFilter()
        let unknown = try fly(&away, sample(at: offBlock, altitudeM: -50, speed: 5), at: 100, surface: rough)
        XCTAssertEqual(unknown.vertical, .airborne)
        XCTAssertNil(unknown.surfaceM)
        XCTAssertEqual(unknown.position.z, -50)
    }

    func testGroundHysteresisThirtyForty() throws {
        var filter = Flight3DOwnshipFilter()
        var nowS = 100.0
        let steps: [(speed: Double, altitudeM: Double, onGround: Bool, why: String)] = [
            (10, 510, true, "slow and 10 m over the surface"),
            (35, 510, true, "between 30 and 40 kt the state is kept"),
            (39.9, 510, true, "still under 40 kt"),
            (40, 510, false, "40 kt ends it"),
            (35, 510, false, "between 30 and 40 kt the state is kept, now the other one"),
            (30, 510, false, "30 kt is not under 30"),
            (29.9, 510, true, "under 30 kt"),
            (10, 580, true, "80 m up: past the 60 m entry height, inside the 90 m exit height"),
            (10, 589, true, "89 m up"),
            (10, 591, false, "91 m up ends it"),
            (10, 580, false, "80 m up is too high to enter"),
            (10, 561, false, "61 m up is too high to enter"),
            (10, 559, true, "59 m up"),
        ]
        for step in steps {
            let drawn = try fly(&filter, sample(altitudeM: step.altitudeM, speed: step.speed), at: nowS)
            XCTAssertEqual(drawn.onGround, step.onGround, "\(step.speed) kt at \(step.altitudeM) m: \(step.why)")
            XCTAssertEqual(drawn.vertical, step.onGround ? .onGround : .airborne)
            XCTAssertEqual(drawn.position.z, step.altitudeM, "the ground state never moves the aircraft")
            nowS += 5
        }
    }

    func testNilSpeedDoesNotDeclareGround() throws {
        // Low and fast, then the feed stops vouching for a speed (as it does whenever it doubts the fix).
        var filter = Flight3DOwnshipFilter()
        XCTAssertEqual(try fly(&filter, sample(altitudeM: 520, speed: 80), at: 100).vertical, .airborne)
        for n in 1 ... 10 {
            let drawn = try fly(&filter, sample(altitudeM: 520, speed: nil), at: 100 + 5 * Double(n), forS: 1)
            XCTAssertFalse(drawn.onGround, "a missing speed is not a low speed (sample \(n))")
            XCTAssertEqual(drawn.vertical, .airborne)
        }
        // On the ground, then no speed: still on the ground.
        XCTAssertEqual(try fly(&filter, sample(altitudeM: 510, speed: 5), at: 200).vertical, .onGround)
        for n in 1 ... 10 {
            let drawn = try fly(&filter, sample(altitudeM: 510, speed: nil), at: 200 + 5 * Double(n), forS: 1)
            XCTAssertTrue(drawn.onGround, "a missing speed does not end the ground state either (sample \(n))")
            XCTAssertEqual(drawn.vertical, .onGround)
        }
        // Height alone can end it: nothing on the ground is 140 m above it.
        XCTAssertEqual(try fly(&filter, sample(altitudeM: 640, speed: nil), at: 300).vertical, .airborne)
        // A filter that has only ever seen samples without a speed never reports the ground.
        var blind = Flight3DOwnshipFilter()
        for n in 0 ..< 10 {
            XCTAssertEqual(try fly(&blind, sample(altitudeM: 505, speed: nil), at: 100 + Double(n), forS: 1).vertical, .airborne)
        }
    }

    func testSlowFlightHighAboveSurfaceIsNotSFC() throws {
        // A helicopter in the hover, or a light aircraft into a strong wind: 5 kt over the ground, 300 m up.
        var filter = Flight3DOwnshipFilter()
        for n in 0 ..< 10 {
            let drawn = try fly(&filter, sample(altitudeM: 800, speed: 5), at: 100 + Double(n), forS: 1)
            // `airborne` is the state the status line gives no tag for; `onGround` is the one tagged SFC.
            XCTAssertEqual(drawn.vertical, .airborne, "slow is not on the ground (sample \(n))")
            XCTAssertFalse(drawn.onGround)
            XCTAssertEqual(drawn.position.z, 800)
        }
        // From the ground straight up, never faster than a walk.
        var lifting = Flight3DOwnshipFilter()
        XCTAssertEqual(try fly(&lifting, sample(altitudeM: 510, speed: 3), at: 100).vertical, .onGround)
        XCTAssertEqual(try fly(&lifting, sample(altitudeM: 800, speed: 3), at: 105).vertical, .airborne)
    }

    func testStartsAirborneUntilSlowAndNearSurface() throws {
        var unknownSpeed = Flight3DOwnshipFilter()
        unknownSpeed.ingest(sample(altitudeM: 510, speed: nil), nowS: 100)
        XCTAssertEqual(try pose(&unknownSpeed, at: 100).vertical, .airborne, "no speed: not on the ground")

        var fast = Flight3DOwnshipFilter()
        fast.ingest(sample(altitudeM: 510, speed: 120), nowS: 100)
        XCTAssertEqual(try pose(&fast, at: 100).vertical, .airborne, "a low pass is flight")
        XCTAssertEqual(try fly(&fast, sample(altitudeM: 510, speed: 25), at: 101).vertical, .onGround, "slow and near: now it is")

        var high = Flight3DOwnshipFilter()
        XCTAssertEqual(try fly(&high, sample(altitudeM: 565, speed: 5), at: 100).vertical, .airborne, "slow but 65 m up")
        XCTAssertEqual(try fly(&high, sample(altitudeM: 555, speed: 5), at: 105).vertical, .onGround)

        var noSurface = Flight3DOwnshipFilter()
        let away = try fly(&noSurface, sample(at: point(150, bearing: 90), altitudeM: 10, speed: 5), at: 100)
        XCTAssertEqual(away.vertical, .airborne, "no drawn surface to be near")
        XCTAssertFalse(away.onGround)

        var noAltitude = Flight3DOwnshipFilter()
        XCTAssertFalse(try fly(&noAltitude, sample(altitudeM: nil, speed: 5), at: 100).onGround, "no altitude to compare")

        var parked = Flight3DOwnshipFilter()
        parked.ingest(sample(altitudeM: 510, speed: 0), nowS: 100)
        XCTAssertEqual(try pose(&parked, at: 100).vertical, .onGround, "slow and near on the very first sample")
    }

    func testNoAltitudeWhenOldOrLastKnown() throws {
        let cases: [(String, Flight3DOwnshipInput)] = [
            ("no altitude", sample(altitudeM: nil)),
            ("an old altitude", sample(altitudeM: 2_000, old: true)),
            ("a last-known position", sample(altitudeM: 2_000, lastKnown: true)),
        ]
        for (what, input) in cases {
            var filter = Flight3DOwnshipFilter()
            _ = try fly(&filter, sample(altitudeM: 2_000), at: 100)
            let drawn = try fly(&filter, input, at: 105, forS: 1)
            XCTAssertEqual(drawn.vertical, .noAltitude, what)
            XCTAssertNil(drawn.altitudeM, "\(what): no number is kept to be shown")
            XCTAssertEqual(drawn.position.z, try XCTUnwrap(drawn.surfaceM), "\(what): drawn on the surface")
            XCTAssertEqual(drawn.isLastKnown, input.isLastKnown)
            // The altitude comes back: taken at once, not eased up from the surface or from the old value.
            filter.ingest(sample(altitudeM: 1_950), nowS: 106)
            let back = try pose(&filter, at: 106)
            XCTAssertEqual(back.position.z, 1_950)
            XCTAssertEqual(back.vertical, .airborne)
        }
    }

    // MARK: Ownship heading and bank

    func testNoCourseDrawsNonDirectionalOwnship() throws {
        var filter = Flight3DOwnshipFilter()
        let noTrack = try fly(&filter, sample(track: nil, speed: 80), at: 100)
        XCTAssertNil(noTrack.headingDeg, "no course has been seen: none is claimed")
        XCTAssertEqual(noTrack.bankDeg, 0)
        let tooSlow = try fly(&filter, sample(track: 200, speed: 1.5), at: 105)
        XCTAssertNil(tooSlow.headingDeg, "a track at walking pace is noise")
        XCTAssertEqual(tooSlow.bankDeg, 0)
        XCTAssertEqual(try fly(&filter, sample(track: 200, speed: 80), at: 110).headingDeg, 200)
        XCTAssertEqual(try fly(&filter, sample(track: nil, speed: 80), at: 115).headingDeg, 200, "once seen, a course is held")

        // The glyph for "no heading" says nothing about direction: a quarter turn maps its corners onto themselves.
        let centre = F3Vec3(x: 1_000, y: -2_000, z: 1_500)
        let color = Flight3DColor(r: 0.8, g: 0.6, b: 0.4, a: 0.9)
        var vertices: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(Flight3DGlyphs.appendAircraft(position: centre, headingDeg: nil, bankDeg: 25, spanM: 100, color: color,
                                                    vertices: &vertices, indices: &indices))
        let corners = positions(vertices).map { $0 - centre }
        XCTAssertEqual(corners.count, 24, "an octahedron: eight faces with their own corners")
        XCTAssertEqual(indices, (0 ..< 24).map { UInt32($0) })
        for corner in corners {
            XCTAssertEqual(corner.length, 35, accuracy: 0.01, "radius 0.35 of the span")
            let turned = F3Vec3(x: -corner.y, y: corner.x, z: corner.z)
            XCTAssertTrue(corners.contains { ($0 - turned).length < 0.01 }, "turned a quarter, \(corner) is still a corner")
        }
        // No bank either, and it is the very shape a contact without a track gets.
        var level: [Float] = [], dart: [Float] = [], scratch: [UInt32] = []
        XCTAssertTrue(Flight3DGlyphs.appendAircraft(position: centre, headingDeg: nil, bankDeg: 0, spanM: 100, color: color,
                                                    vertices: &level, indices: &scratch))
        XCTAssertTrue(Flight3DGlyphs.appendDart(position: centre, headingDeg: nil, spanM: 100, color: color,
                                                vertices: &dart, indices: &scratch))
        XCTAssertEqual(vertices, level)
        XCTAssertEqual(vertices, dart)

        var outline: [F3Vec3] = []
        Flight3DGlyphs.outline(position: centre, headingDeg: nil, bankDeg: 25, spanM: 100, aircraft: true, into: &outline)
        XCTAssertEqual(outline.count, 5, "the octahedron's horizontal square, closed")
        XCTAssertEqual(outline.first, outline.last)
        for corner in outline.map({ $0 - centre }) {
            XCTAssertEqual(corner.z, 0)
            XCTAssertEqual(corner.length, 35, accuracy: 1.0e-9)
            XCTAssertTrue(outline.contains { ($0 - centre - F3Vec3(x: -corner.y, y: corner.x, z: 0)).length < 1.0e-9 })
        }
    }

    func testHeadingShortestArcAcrossNorth() throws {
        var filter = Flight3DOwnshipFilter()
        filter.ingest(sample(track: 350), nowS: 100)
        XCTAssertEqual(try pose(&filter, at: 100).headingDeg, 350, "the first course is taken at once")
        filter.ingest(sample(track: 10), nowS: 100)
        var lastArc = 0.0
        for tick in 1 ... 120 {
            let heading = try XCTUnwrap(pose(&filter, at: 100 + 0.05 * Double(tick)).headingDeg)
            XCTAssertTrue(heading >= 0 && heading < 360)
            let arc = Flight3DGeo.wrap180(heading - 350)
            XCTAssertGreaterThanOrEqual(arc, lastArc - 1.0e-9, "turning right, through north")
            XCTAssertLessThanOrEqual(arc, 20 + 1.0e-9, "never the long way round, never past the track")
            if tick == 10 { XCTAssertEqual(arc, 20 * (1 - exp(-1)), accuracy: 0.1, "eased with a 0.5 s constant") }
            lastArc = arc
        }
        XCTAssertEqual(try pose(&filter, at: 107).headingDeg, 10)

        // And back the other way.
        filter.ingest(sample(track: 340), nowS: 107)
        for tick in 1 ... 120 {
            let heading = try XCTUnwrap(pose(&filter, at: 107 + 0.05 * Double(tick)).headingDeg)
            let arc = Flight3DGeo.wrap180(heading - 10)
            XCTAssertTrue(arc <= 1.0e-9 && arc >= -30 - 1.0e-9, "turning left through north, got \(heading)")
        }
        XCTAssertEqual(try pose(&filter, at: 114).headingDeg, 340)

        // Held while there is no track or the speed is too low for one; followed again at a speed nobody vouches for.
        XCTAssertEqual(try fly(&filter, sample(track: nil), at: 115).headingDeg, 340)
        XCTAssertEqual(try fly(&filter, sample(track: 200, speed: 2.8), at: 120).headingDeg, 340)
        XCTAssertEqual(try fly(&filter, sample(track: 200, speed: nil), at: 125, forS: 10).headingDeg, 200)
    }

    func testBankSignBoundGatesAndDecay() throws {
        let standard = coordinatedBankDeg(speedKt: 120, ratePerS: 3)
        XCTAssertEqual(standard, 18.24, accuracy: 0.01, "a standard-rate turn at 120 kt")

        var right = Flight3DOwnshipFilter()
        let rightBanks = try turn(&right, from: 100, seconds: 12, track: 0, ratePerS: 3, speed: 120)
        XCTAssertEqual(try XCTUnwrap(rightBanks.last), standard, accuracy: 0.1, "a right turn: right wing down, positive")
        XCTAssertEqual(rightBanks, rightBanks.sorted(), "rolling in smoothly")
        XCTAssertEqual(rightBanks[9], 0, "one fix gives no turn rate")
        XCTAssertTrue(rightBanks.allSatisfy { $0 >= 0 && $0 <= standard + 1.0e-9 }, "never past the estimate")

        var left = Flight3DOwnshipFilter()
        let leftBanks = try turn(&left, from: 100, seconds: 12, track: 0, ratePerS: -3, speed: 120)
        XCTAssertEqual(leftBanks, rightBanks.map { -$0 }, "a left turn is the mirror image")

        var steep = Flight3DOwnshipFilter()
        let steepBanks = try turn(&steep, from: 100, seconds: 12, track: 0, ratePerS: 10, speed: 300)
        XCTAssertGreaterThan(coordinatedBankDeg(speedKt: 300, ratePerS: 10), 60)
        XCTAssertTrue(steepBanks.allSatisfy { $0 <= Flight3DLimits.bankMaxDeg }, "bounded")
        XCTAssertEqual(try XCTUnwrap(steepBanks.last), Flight3DLimits.bankMaxDeg, accuracy: 0.1)

        try assertBankGatesHold()

        // Decay: the fixes stop in the turn. For two seconds the estimate stands; then the wings level.
        let lastFixS = 111.0
        XCTAssertEqual(try pose(&right, at: lastFixS + 2).bankDeg, standard, accuracy: 0.1, "a fix up to 2 s old still counts")
        XCTAssertTrue(right.isAnimating(nowS: lastFixS + 2))
        var lastBank = standard
        for tick in 1 ... 150 {
            let nowS = lastFixS + 2 + 0.1 * Double(tick)
            let bank = try pose(&right, at: nowS).bankDeg
            XCTAssertLessThanOrEqual(bank, lastBank, "levelling, monotonically (t = \(nowS))")
            XCTAssertGreaterThanOrEqual(bank, 0, "and not through level")
            if tick == 12 { XCTAssertEqual(bank, standard * exp(-1), accuracy: 0.7, "eased with a 1.2 s constant") }
            lastBank = bank
        }
        XCTAssertEqual(lastBank, 0, "level in the end, exactly")

        // Rolling out: straight fixes level the wings while they keep coming.
        let rollOut = try turn(&left, from: 112, seconds: 12, track: 327, ratePerS: 0, speed: 120)
        XCTAssertEqual(try XCTUnwrap(rollOut.last), 0)
    }

    /// Each of these turns would bank the model by the formula; none may.
    private func assertBankGatesHold() throws {
        var slow = Flight3DOwnshipFilter()
        XCTAssertGreaterThan(coordinatedBankDeg(speedKt: 39, ratePerS: 10), 15)
        XCTAssertTrue(try turn(&slow, from: 100, seconds: 6, track: 0, ratePerS: 10, speed: 39).allSatisfy { $0 == 0 }, "under 40 kt")
        var unvouched = Flight3DOwnshipFilter()
        XCTAssertTrue(try turn(&unvouched, from: 100, seconds: 6, track: 0, ratePerS: 3, speed: nil).allSatisfy { $0 == 0 }, "no speed")
        var lastKnown = Flight3DOwnshipFilter()
        XCTAssertTrue(try turn(&lastKnown, from: 100, seconds: 6, track: 0, ratePerS: 3, speed: 120, lastKnown: true)
            .allSatisfy { $0 == 0 }, "a last-known position is not turning")
        var sparse = Flight3DOwnshipFilter()
        sparse.ingest(sample(track: 0, fixAtS: 100), nowS: 100)
        _ = try pose(&sparse, at: 100)
        sparse.ingest(sample(track: 12, fixAtS: 104), nowS: 104)
        for tick in 0 ... 20 { XCTAssertEqual(try pose(&sparse, at: 104 + 0.1 * Double(tick)).bankDeg, 0, "fixes 4 s apart") }
        var crowded = Flight3DOwnshipFilter()
        crowded.ingest(sample(track: 0, fixAtS: 100), nowS: 100)
        _ = try pose(&crowded, at: 100)
        crowded.ingest(sample(track: 1, fixAtS: 100.1), nowS: 100.1)
        for tick in 1 ... 20 { XCTAssertEqual(try pose(&crowded, at: 100 + 0.1 * Double(tick)).bankDeg, 0, "fixes 0.1 s apart") }
        var noFixTime = Flight3DOwnshipFilter()
        for second in 0 ..< 6 {
            noFixTime.ingest(sample(track: 3 * Double(second), fixAtS: nil), nowS: 100 + Double(second))
            XCTAssertEqual(try pose(&noFixTime, at: 100 + Double(second)).bankDeg, 0, "no fix time: no rate")
        }
    }

    func testBankZeroWhenSynthesisOff() throws {
        var off = Flight3DOwnshipFilter(synthesiseBank: false)
        let banks = try turn(&off, from: 100, seconds: 12, track: 0, ratePerS: 3, speed: 120)
        XCTAssertTrue(banks.allSatisfy { $0 == 0 }, "synthesis off: wings level in every frame")
        XCTAssertEqual(try XCTUnwrap(pose(&off, at: 113).headingDeg), 33, accuracy: 0.5, "the heading still follows the track")

        // The app's filter takes the one constant.
        var standard = Flight3DOwnshipFilter(), explicit = Flight3DOwnshipFilter(synthesiseBank: Flight3DLimits.synthesiseBank)
        let standardBanks = try turn(&standard, from: 100, seconds: 6, track: 0, ratePerS: 3, speed: 120)
        XCTAssertEqual(standardBanks, try turn(&explicit, from: 100, seconds: 6, track: 0, ratePerS: 3, speed: 120))
        XCTAssertEqual(standardBanks.contains { $0 != 0 }, Flight3DLimits.synthesiseBank)
    }

    // MARK: Glyphs

    private let floats = Flight3DLimits.vertexFloats
    private let glyphColor = Flight3DColor(r: 0.8, g: 0.6, b: 0.4, a: 0.9)

    private typealias AppendGlyph = (inout [Float], inout [UInt32]) -> Bool
    /// `reach`: how far the glyph's furthest corner is from its centre, in spans (the tailplane's corners and
    /// the dart's tail corners lie a little outside the half span).
    private typealias GlyphCase = (name: String, vertexCount: Int, indexCount: Int, reach: Double, append: AppendGlyph)

    private func positions(_ vertices: [Float], from first: Int = 0) -> [F3Vec3] {
        stride(from: first * floats, to: vertices.count, by: floats).map {
            F3Vec3(x: Double(vertices[$0]), y: Double(vertices[$0 + 1]), z: Double(vertices[$0 + 2]))
        }
    }

    /// Every glyph the engine writes, with a span of 50 m (the disc: a radius of 25 m) at `at`.
    private func glyphCases(at: F3Vec3) -> [GlyphCase] {
        let color = glyphColor
        return [
            ("aircraft", 36, 36, 0.5126, { Flight3DGlyphs.appendAircraft(position: at, headingDeg: 45, bankDeg: 10, spanM: 50,
                                                                         color: color, vertices: &$0, indices: &$1) }),
            ("dart", 6, 6, 0.6103, { Flight3DGlyphs.appendDart(position: at, headingDeg: 45, spanM: 50, color: color,
                                                               vertices: &$0, indices: &$1) }),
            ("octahedron", 24, 24, 0.35, { Flight3DGlyphs.appendDart(position: at, headingDeg: nil, spanM: 50, color: color,
                                                                     vertices: &$0, indices: &$1) }),
            ("disc", 13, 36, 0.5, { Flight3DGlyphs.appendDisc(centre: at, radiusM: 25, color: color, vertices: &$0, indices: &$1) }),
        ]
    }

    /// Appended after other geometry, a glyph writes whole vertices in the shared layout and indices that
    /// continue from the vertices already there.
    private func assertWritesWholeGlyph(_ glyph: GlyphCase, at: F3Vec3) {
        var vertices = [Float](repeating: 0, count: 5 * floats), indices: [UInt32] = [0, 1, 2]
        XCTAssertTrue(glyph.append(&vertices, &indices), glyph.name)
        XCTAssertEqual(vertices.count, (5 + glyph.vertexCount) * floats, "\(glyph.name): vertices")
        XCTAssertEqual(indices.count, 3 + glyph.indexCount, "\(glyph.name): indices")
        XCTAssertEqual(indices.count % 3, 0)
        XCTAssertTrue(indices.dropFirst(3).allSatisfy { $0 >= 5 && Int($0) < 5 + glyph.vertexCount }, "\(glyph.name): index range")
        for vertex in 5 ..< 5 + glyph.vertexCount {
            XCTAssertEqual(vertices[vertex * floats + 6], 0.9, "\(glyph.name): shading keeps the alpha")
            XCTAssertEqual(vertices[vertex * floats + 7], 0, "\(glyph.name): aux is the terrain's channel")
            let shade = vertices[vertex * floats + 3] / 0.8
            XCTAssertTrue(shade >= 0.70 - 1.0e-4 && shade <= 1 + 1.0e-4, "\(glyph.name): shade \(shade)")
        }
        let far = positions(vertices, from: 5).map { ($0 - at).length }.max() ?? 0
        XCTAssertEqual(far, glyph.reach * 50, accuracy: 0.01, "\(glyph.name): sized by its span and no larger")
    }

    /// With exactly enough room a glyph is written to the last slot; one vertex or one index short of it,
    /// nothing at all is written to either array.
    private func assertRespectsCaps(_ glyph: GlyphCase) {
        let maxFloats = Flight3DLimits.maxDynamicVertices * floats, maxIndices = Flight3DLimits.maxDynamicIndices
        var fullVertices = [Float](repeating: 0, count: maxFloats - glyph.vertexCount * floats)
        var fullIndices = [UInt32](repeating: 0, count: maxIndices - glyph.indexCount)
        XCTAssertTrue(glyph.append(&fullVertices, &fullIndices), "\(glyph.name): fits exactly")
        XCTAssertEqual(fullVertices.count, maxFloats)
        XCTAssertEqual(fullIndices.count, maxIndices)
        XCTAssertFalse(glyph.append(&fullVertices, &fullIndices), "\(glyph.name): both full")
        XCTAssertEqual(fullVertices.count, maxFloats)
        XCTAssertEqual(fullIndices.count, maxIndices)

        var tightVertices = [Float](repeating: 0, count: maxFloats - (glyph.vertexCount - 1) * floats)
        var roomyIndices: [UInt32] = []
        XCTAssertFalse(glyph.append(&tightVertices, &roomyIndices), "\(glyph.name): one vertex short")
        XCTAssertEqual(tightVertices.count, maxFloats - (glyph.vertexCount - 1) * floats, "nothing appended")
        XCTAssertTrue(roomyIndices.isEmpty, "not even the indices")

        var roomyVertices: [Float] = []
        var tightIndices = [UInt32](repeating: 0, count: maxIndices - glyph.indexCount + 1)
        XCTAssertFalse(glyph.append(&roomyVertices, &tightIndices), "\(glyph.name): one index short")
        XCTAssertTrue(roomyVertices.isEmpty, "not even the vertices")
        XCTAssertEqual(tightIndices.count, maxIndices - glyph.indexCount + 1)
    }

    func testGlyphSpanAndCaps() throws {
        // 46 pt of a 1,032 pt view with a 40 degree field of view, seen from 2,222 m.
        let span = Flight3DGlyphs.spanM(spanPt: 46, distanceM: 2_222, fovYDeg: 40, viewHeightPt: 1_032, minSpanM: 12)
        XCTAssertEqual(span, 46 * 2_222 * 2 * tan(20 * Double.pi / 180) / 1_032, accuracy: 1.0e-9)
        XCTAssertEqual(span, 72.1, accuracy: 0.1)
        XCTAssertEqual(Flight3DGlyphs.spanM(spanPt: 46, distanceM: 4_444, fovYDeg: 40, viewHeightPt: 1_032, minSpanM: 12), 2 * span,
                       accuracy: 1.0e-9, "twice as far, twice the span: the same size on screen")
        XCTAssertEqual(Flight3DGlyphs.spanM(spanPt: 46, distanceM: 100, fovYDeg: 40, viewHeightPt: 1_032, minSpanM: 12), 12,
                       "close to the eye it is not drawn smaller than an aircraft")
        XCTAssertEqual(Flight3DGlyphs.spanM(spanPt: 46, distanceM: 2_222, fovYDeg: 40, viewHeightPt: 0, minSpanM: 12), 12,
                       "a view with no height gives the floor, not infinity")

        let at = F3Vec3(x: 100, y: 200, z: 300)
        for glyph in glyphCases(at: at) {
            assertWritesWholeGlyph(glyph, at: at)
            assertRespectsCaps(glyph)
        }

        // The disc lies flat: a centre and twelve points on its circle.
        var vertices: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(Flight3DGlyphs.appendDisc(centre: at, radiusM: 25, color: glyphColor, vertices: &vertices, indices: &indices))
        let disc = positions(vertices)
        XCTAssertEqual(disc[0], at)
        for rim in disc.dropFirst() {
            XCTAssertEqual(rim.z, 300)
            XCTAssertEqual((rim - at).length, 25, accuracy: 0.001)
        }
        XCTAssertEqual(Set(indices).count, 13, "every point is used")
    }

    private let glyphAt = F3Vec3(x: 1_000, y: -2_000, z: 1_500)
    private let sin20 = sin(20 * Double.pi / 180), cos20 = cos(20 * Double.pi / 180)

    /// The aircraft glyph with a 100 m span at `glyphAt`: its corners relative to that point, and the raw vertices.
    private func aircraftGlyph(heading: Double, bank: Double) -> (points: [F3Vec3], vertices: [Float]) {
        var vertices: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(Flight3DGlyphs.appendAircraft(position: glyphAt, headingDeg: heading, bankDeg: bank, spanM: 100,
                                                    color: glyphColor, vertices: &vertices, indices: &indices))
        XCTAssertEqual(indices, (0 ..< 36).map { UInt32($0) }, "twelve triangles with their own corners")
        return (positions(vertices).map { $0 - glyphAt }, vertices)
    }

    private func assertNear(_ a: F3Vec3?, _ b: F3Vec3, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(((a ?? F3Vec3(x: .infinity, y: 0, z: 0)) - b).length, 0.01, what, file: file, line: line)
    }

    func testAircraftGlyphNoseAlongHeadingAndRightWingDownForPositiveBank() throws {
        // Heading east, wings level: the nose is the point furthest east, the right wing tip the furthest south.
        let east = aircraftGlyph(heading: 90, bank: 0).points
        assertNear(east.max { $0.x < $1.x }, F3Vec3(x: 50, y: 0, z: 0), "nose 50 m east of the centre")
        assertNear(east.min { $0.x < $1.x }, F3Vec3(x: -50, y: 0, z: 0), "tail 50 m west")
        assertNear(east.min { $0.y < $1.y }, F3Vec3(x: 2, y: -50, z: 0), "right wing tip to the south")
        assertNear(east.max { $0.y < $1.y }, F3Vec3(x: 2, y: 50, z: 0), "left wing tip to the north")
        assertNear(east.max { $0.z < $1.z }, F3Vec3(x: -48, y: 0, z: 16), "the fin stands up at the tail")

        let north = aircraftGlyph(heading: 0, bank: 0).points
        assertNear(north.max { $0.y < $1.y }, F3Vec3(x: 0, y: 50, z: 0), "heading 000: nose north")
        assertNear(north.max { $0.x < $1.x }, F3Vec3(x: 50, y: 2, z: 0), "right wing east")
        let southWest = aircraftGlyph(heading: 225, bank: 0).points
        let half = 50 * 0.5.squareRoot(), toSouthWest = Flight3DLocalFrame.direction(trueDeg: 225)
        assertNear(southWest.max { $0.dot(toSouthWest) < $1.dot(toSouthWest) }, F3Vec3(x: -half, y: -half, z: 0),
                   "heading 225: nose south-west")

        // A positive bank puts the RIGHT wing down and leaves the nose on its axis.
        let banked = aircraftGlyph(heading: 0, bank: 20).points
        assertNear(banked.max { $0.x < $1.x }, F3Vec3(x: 50 * cos20, y: 2, z: -50 * sin20), "right wing tip 17 m down")
        assertNear(banked.min { $0.x < $1.x }, F3Vec3(x: -50 * cos20, y: 2, z: 50 * sin20), "left wing tip 17 m up")
        assertNear(banked.max { $0.y < $1.y }, F3Vec3(x: 0, y: 50, z: 0), "the nose does not move")
        let bankedEast = aircraftGlyph(heading: 90, bank: 20).points
        assertNear(bankedEast.min { $0.y < $1.y }, F3Vec3(x: 2, y: -50 * cos20, z: -50 * sin20),
                   "banked after turning: still the right wing")
        let bankedLeft = aircraftGlyph(heading: 0, bank: -20).points
        assertNear(bankedLeft.max { $0.x < $1.x }, F3Vec3(x: 50 * cos20, y: 2, z: 50 * sin20), "a negative bank: right wing up")

        assertFlatShaded(aircraftGlyph(heading: 0, bank: 0))
        assertOutlinesFollowTheModel()

        // A contact's dart: nose along its track, a fin at the tail.
        var vertices: [Float] = [], indices: [UInt32] = []
        XCTAssertTrue(Flight3DGlyphs.appendDart(position: glyphAt, headingDeg: 90, spanM: 100, color: glyphColor,
                                                vertices: &vertices, indices: &indices))
        let dart = positions(vertices).map { $0 - glyphAt }
        assertNear(dart.max { $0.x < $1.x }, F3Vec3(x: 50, y: 0, z: 0), "dart nose east")
        assertNear(dart.max { $0.z < $1.z }, F3Vec3(x: -50, y: 0, z: 25), "dart fin at the tail")
    }

    /// Flat shading: one brightness a triangle, from the terrain's light. A level face gets 0.70 + 0.30 x 0.7071.
    private func assertFlatShaded(_ level: (points: [F3Vec3], vertices: [Float])) {
        var levelFaces = 0
        for triangle in 0 ..< 12 {
            let reds = (0 ..< 3).map { level.vertices[(triangle * 3 + $0) * floats + 3] }
            XCTAssertEqual(reds[0], reds[1])
            XCTAssertEqual(reds[0], reds[2])
            if (0 ..< 3).allSatisfy({ level.points[triangle * 3 + $0].z == 0 }) {
                levelFaces += 1
                XCTAssertEqual(Double(reds[0]), 0.8 * (0.70 + 0.30 * 0.7071), accuracy: 0.001)
            }
        }
        XCTAssertEqual(levelFaces, 3, "the two wing triangles and the tailplane")
    }

    /// The outline drawn for a hollow form: closed, nose first, banked with the aircraft model; a dart's is
    /// never banked.
    private func assertOutlinesFollowTheModel() {
        let at = glyphAt
        var outline: [F3Vec3] = []
        Flight3DGlyphs.outline(position: at, headingDeg: 90, bankDeg: 0, spanM: 100, aircraft: true, into: &outline)
        XCTAssertEqual(outline.count, Flight3DGlyphs.maxOutlinePoints)
        XCTAssertEqual(outline.first, outline.last, "closed: the last point is the first again")
        assertNear(outline.first.map { $0 - at }, F3Vec3(x: 50, y: 0, z: 0), "nose first")
        assertNear(outline.min { $0.y < $1.y }.map { $0 - at }, F3Vec3(x: 2, y: -50, z: 0), "through the right wing tip")
        XCTAssertTrue(outline.allSatisfy { $0.z == at.z }, "flat while level")
        Flight3DGlyphs.outline(position: at, headingDeg: 0, bankDeg: 20, spanM: 100, aircraft: true, into: &outline)
        assertNear(outline.max { $0.x < $1.x }.map { $0 - at }, F3Vec3(x: 50 * cos20, y: 2, z: -50 * sin20), "banked like the model")
        XCTAssertEqual(outline.count, Flight3DGlyphs.maxOutlinePoints, "refilled, not appended to")

        Flight3DGlyphs.outline(position: at, headingDeg: 90, bankDeg: 20, spanM: 100, aircraft: false, into: &outline)
        XCTAssertEqual(outline.count, 4)
        XCTAssertEqual(outline.first, outline.last)
        assertNear(outline.first.map { $0 - at }, F3Vec3(x: 50, y: 0, z: 0), "dart nose first")
        XCTAssertTrue(outline.allSatisfy { $0.z == at.z }, "a dart has no bank")
    }

    // MARK: Camera

    private let aircraft = F3Vec3(x: 1_200, y: -800, z: 2_000)
    private let tablet = Flight3DViewport(widthPt: 1_376, heightPt: 1_032, scale: 1, topInsetPt: 0, bottomInsetPt: 0)

    private func solve(_ camera: Flight3DCamera, ownship: F3Vec3? = nil, viewport: Flight3DViewport? = nil,
                       surface: Flight3DTerrainSurface = Flight3DOwnshipCameraTests.flat,
                       file: StaticString = #filePath, line: UInt = #line) throws -> Flight3DCameraSolution {
        try XCTUnwrap(camera.solve(ownship: ownship ?? aircraft, surface: surface, viewport: viewport ?? tablet), file: file, line: line)
    }

    /// Where a world point lands on screen, as fractions of the view's width and height (origin top-left).
    private func screen(_ point: F3Vec3, _ solution: Flight3DCameraSolution, _ viewport: Flight3DViewport,
                        file: StaticString = #filePath, line: UInt = #line) throws -> (x: Double, y: Double) {
        let at = try XCTUnwrap(viewport.point(solution.viewProjection.transform(point)), "the point is not on screen",
                               file: file, line: line)
        return (at.xPt / viewport.widthPt, at.yPt / viewport.heightPt)
    }

    /// A point at the aircraft's own altitude, 80 NM ahead of the view: as good as the horizon.
    private func horizonPoint(_ solution: Flight3DCameraSolution, from ownship: F3Vec3) -> F3Vec3 {
        ownship + Flight3DLocalFrame.direction(trueDeg: solution.yawDeg).scaled(80 * mPerNm)
    }

    /// The eye's elevation over the aircraft, degrees.
    private func elevationDeg(_ solution: Flight3DCameraSolution, over ownship: F3Vec3) -> Double {
        let offset = solution.eye - ownship
        return atan2(offset.z, (offset.x * offset.x + offset.y * offset.y).squareRoot()) * 180 / .pi
    }

    func testInitDefaultsChaseTenMiles() throws {
        var camera = Flight3DCamera()
        XCTAssertEqual(camera.mode, .chase)
        XCTAssertEqual(camera.rangeNm, 10)
        XCTAssertEqual(camera.rangeNm, Flight3DLimits.rangeStepsNm[1])
        XCTAssertEqual(camera.yawOffsetDeg, 0)
        XCTAssertEqual(camera.elevationOffsetDeg, 0)
        XCTAssertEqual(camera.followedTrackDeg, 0)
        XCTAssertNil(camera.lastTouchAtS)
        XCTAssertFalse(camera.isAnimating(nowS: 100))
        XCTAssertNil(camera.nextTimedChangeS(nowS: 100))
        XCTAssertEqual(camera, Flight3DCamera())

        let solution = try solve(camera)
        XCTAssertEqual(solution.distanceM, 0.12 * 10 * mPerNm, accuracy: 0.01, "the tether is 12 % of the range")
        XCTAssertEqual(solution.yawDeg, 0)
        XCTAssertEqual(solution.fovYDeg, Flight3DProjection.fovYDeg(aspect: tablet.aspect))
        XCTAssertEqual(solution.farM, Flight3DLimits.farM)

        camera.cycleRange()
        XCTAssertEqual(camera.rangeNm, 20)
        camera.cycleRange()
        XCTAssertEqual(camera.rangeNm, 5, "after the last step comes the first")
        XCTAssertEqual(try solve(camera).distanceM, 0.12 * 5 * mPerNm, accuracy: 0.01)
        camera.cycleRange()
        XCTAssertEqual(camera.rangeNm, 10)
        camera.toggleMode()
        XCTAssertEqual(camera.mode, .above)
        camera.toggleMode()
        XCTAssertEqual(camera.mode, .chase)

        XCTAssertNil(camera.solve(ownship: aircraft, surface: Self.flat,
                                  viewport: Flight3DViewport(widthPt: 0, heightPt: 0, scale: 1, topInsetPt: 0, bottomInsetPt: 0)),
                     "a view that has no size yet has no camera")
        XCTAssertNil(camera.solve(ownship: aircraft, surface: Self.flat,
                                  viewport: Flight3DViewport(widthPt: 400, heightPt: 0.5, scale: 1, topInsetPt: 0, bottomInsetPt: 0)))
    }

    func testChaseFramingPutsAircraftAndHorizonAtFractions() throws {
        XCTAssertEqual(Flight3DCamera.framing(mode: .chase, aspect: 1.6).horizon, 0.15)
        XCTAssertEqual(Flight3DCamera.framing(mode: .chase, aspect: 1.6).aircraft, 0.66)
        XCTAssertEqual(Flight3DCamera.framing(mode: .chase, aspect: 1).aircraft, 0.66)
        XCTAssertEqual(Flight3DCamera.framing(mode: .chase, aspect: 0.6).horizon, 0.28, "a tall band: less sky")
        XCTAssertEqual(Flight3DCamera.framing(mode: .chase, aspect: 0.6).aircraft, 0.70)
        XCTAssertEqual(Flight3DCamera.framing(mode: .above, aspect: 1.6).aircraft, 0.50)

        var camera = Flight3DCamera()
        for track in [0.0, 135, 270] {
            camera.followedTrackDeg = track
            let solution = try solve(camera)
            let own = try screen(aircraft, solution, tablet)
            XCTAssertEqual(own.y, 0.66, accuracy: 0.01, "the aircraft, 66 % down the view (track \(track))")
            XCTAssertEqual(own.x, 0.5, accuracy: 1.0e-6, "and centred")
            let horizon = try screen(horizonPoint(solution, from: aircraft), solution, tablet)
            XCTAssertEqual(horizon.y, 0.15, accuracy: 0.02, "the horizon, 15 % down")
            XCTAssertEqual(horizon.x, 0.5, accuracy: 1.0e-6)
        }

        // Upright phone, no insets: the tall framing.
        let phone = Flight3DViewport(widthPt: 393, heightPt: 852, scale: 3, topInsetPt: 0, bottomInsetPt: 0)
        camera.followedTrackDeg = 40
        let solution = try solve(camera, viewport: phone)
        XCTAssertEqual(try screen(aircraft, solution, phone).y, 0.70, accuracy: 0.01)
        XCTAssertEqual(try screen(horizonPoint(solution, from: aircraft), solution, phone).y, 0.28, accuracy: 0.02)
    }

    func testFramingUsesVisibleBandBetweenInsets() throws {
        let covered = Flight3DViewport(widthPt: 1_376, heightPt: 1_032, scale: 1, topInsetPt: 280, bottomInsetPt: 150)
        XCTAssertEqual(covered.bandHeightPt, 602)
        let framing = Flight3DCamera.screenFraming(mode: .chase, viewport: covered)
        XCTAssertEqual(framing.aircraft, (280 + 0.66 * 602) / 1_032, accuracy: 1.0e-12)
        XCTAssertEqual(framing.horizon, (280 + 0.15 * 602) / 1_032, accuracy: 1.0e-12)
        var camera = Flight3DCamera()
        camera.followedTrackDeg = 75
        let solution = try solve(camera, viewport: covered)
        XCTAssertEqual(try screen(aircraft, solution, covered).y, 0.656, accuracy: 0.01, "66 % down the band, not the view")
        XCTAssertEqual(try screen(horizonPoint(solution, from: aircraft), solution, covered).y, 0.359, accuracy: 0.02)

        // A phone in landscape with the strips open: 17 pt of band. The fractions are clamped onto the screen.
        let sliver = Flight3DViewport(widthPt: 852, heightPt: 393, scale: 3, topInsetPt: 280, bottomInsetPt: 96)
        XCTAssertEqual(sliver.bandHeightPt, 17)
        let tight = Flight3DCamera.screenFraming(mode: .chase, viewport: sliver)
        XCTAssertGreaterThanOrEqual(tight.horizon, Flight3DLimits.framingHorizonMin)
        XCTAssertLessThanOrEqual(tight.aircraft, Flight3DLimits.framingAircraftMax)
        XCTAssertGreaterThanOrEqual(tight.aircraft - tight.horizon, Flight3DLimits.framingMinGap - 1.0e-12)
        XCTAssertEqual(tight.aircraft, tight.horizon + Flight3DLimits.framingMinGap, accuracy: 1.0e-12, "pushed apart to the least gap")
        let squeezed = try solve(camera, viewport: sliver)
        let own = try screen(aircraft, squeezed, sliver)
        let horizon = try screen(horizonPoint(squeezed, from: aircraft), squeezed, sliver)
        XCTAssertTrue(own.y > 0 && own.y < 1, "the aircraft is on screen")
        XCTAssertEqual(own.y, tight.aircraft, accuracy: 0.01)
        XCTAssertGreaterThan(own.y, horizon.y, "below the horizon")
        XCTAssertGreaterThanOrEqual(elevationDeg(squeezed, over: aircraft), Flight3DLimits.minElevationDeg - 1.0e-9)

        // Chrome over the whole view, and a band that is all the view: both still give fractions on screen.
        for (top, bottom) in [(393.0, 0.0), (0.0, 393.0), (500.0, 500.0), (0.0, 0.0)] {
            let view = Flight3DViewport(widthPt: 852, heightPt: 393, scale: 3, topInsetPt: top, bottomInsetPt: bottom)
            for mode in [Flight3DCameraMode.chase, .above] {
                let fractions = Flight3DCamera.screenFraming(mode: mode, viewport: view)
                XCTAssertGreaterThanOrEqual(fractions.horizon, Flight3DLimits.framingHorizonMin)
                XCTAssertLessThanOrEqual(fractions.aircraft, Flight3DLimits.framingAircraftMax)
                XCTAssertGreaterThanOrEqual(fractions.aircraft - fractions.horizon, Flight3DLimits.framingMinGap - 1.0e-12)
                var any = Flight3DCamera()
                any.mode = mode
                let solved = try solve(any, viewport: view)
                XCTAssertEqual(try screen(aircraft, solved, view).y, fractions.aircraft, accuracy: 0.01, "insets \(top)/\(bottom), \(mode)")
            }
        }
    }

    func testAboveLooksDownSixtyDegrees() throws {
        var camera = Flight3DCamera()
        camera.toggleMode()
        camera.followedTrackDeg = 300
        let solution = try solve(camera)
        XCTAssertEqual(elevationDeg(solution, over: aircraft), 60, accuracy: 0.01)
        XCTAssertEqual(solution.pitchDownDeg, 60, accuracy: 0.01, "with the aircraft in the middle the view looks straight at it")
        XCTAssertEqual(solution.distanceM, 0.35 * 10 * mPerNm, accuracy: 0.01, "35 % of the range away")
        let own = try screen(aircraft, solution, tablet)
        XCTAssertEqual(own.y, 0.50, accuracy: 0.01)
        XCTAssertEqual(own.x, 0.5, accuracy: 1.0e-6)
        // Still track-up: a point ahead on the track is above the aircraft on screen.
        let ahead = try screen(aircraft + Flight3DLocalFrame.direction(trueDeg: 300).scaled(mPerNm), solution, tablet)
        XCTAssertLessThan(ahead.y, own.y)
        XCTAssertEqual(ahead.x, 0.5, accuracy: 1.0e-6)
    }

    func testYawFollowsTrackShortestArcAndFreezesWhenSlow() throws {
        var camera = Flight3DCamera()
        camera.followedTrackDeg = 350
        var lastArc = 0.0
        for tick in 1 ... 150 {
            let nowS = 100 + 0.1 * Double(tick)
            camera.advance(trackDeg: 10, speedKt: 100, dtS: 0.1, nowS: nowS)
            XCTAssertTrue(camera.followedTrackDeg >= 0 && camera.followedTrackDeg < 360)
            let arc = Flight3DGeo.wrap180(camera.followedTrackDeg - 350)
            XCTAssertGreaterThanOrEqual(arc, lastArc - 1.0e-9, "turning right, through north")
            XCTAssertLessThanOrEqual(arc, 20 + 1.0e-9, "never the long way round, never past the track")
            if tick == 10 {
                XCTAssertEqual(arc, 20 * (1 - exp(-1)), accuracy: 0.1, "eased with a 1 s constant")
                XCTAssertTrue(camera.isAnimating(nowS: nowS), "still turning: frames are needed")
            }
            lastArc = arc
        }
        XCTAssertEqual(camera.followedTrackDeg, 10)
        XCTAssertFalse(camera.isAnimating(nowS: 115))
        XCTAssertEqual(try solve(camera).yawDeg, 10)

        // Frozen below the speed at which a track means anything, and with no track at all.
        for tick in 1 ... 20 { camera.advance(trackDeg: 200, speedKt: 2.8, dtS: 0.1, nowS: 115 + 0.1 * Double(tick)) }
        XCTAssertEqual(camera.followedTrackDeg, 10)
        XCTAssertFalse(camera.isAnimating(nowS: 117))
        for tick in 1 ... 20 { camera.advance(trackDeg: nil, speedKt: 100, dtS: 0.1, nowS: 117 + 0.1 * Double(tick)) }
        XCTAssertEqual(camera.followedTrackDeg, 10)
        // A speed nobody vouches for does not freeze it.
        for tick in 1 ... 150 { camera.advance(trackDeg: 200, speedKt: nil, dtS: 0.1, nowS: 119 + 0.1 * Double(tick)) }
        XCTAssertEqual(camera.followedTrackDeg, 200)
        // 2.9 kt is enough.
        camera.advance(trackDeg: 180, speedKt: 2.9, dtS: 0.1, nowS: 135)
        XCTAssertLessThan(camera.followedTrackDeg, 200)
    }

    func testDragClampsElevationEightToEighty() throws {
        var camera = Flight3DCamera()
        let rest = elevationDeg(try solve(camera), over: aircraft)
        XCTAssertTrue(rest > 15 && rest < 30, "the chase view sits some 20 degrees above the aircraft, got \(rest)")

        camera.drag(dxPt: 100, dyPt: 40, nowS: 100)
        XCTAssertEqual(camera.yawOffsetDeg, -100 * Flight3DLimits.dragYawDegPerPt, "a drag to the right turns the view left")
        XCTAssertEqual(camera.elevationOffsetDeg, 40 * Flight3DLimits.dragElevationDegPerPt, "a drag down raises the eye")
        XCTAssertEqual(camera.lastTouchAtS, 100)
        let dragged = try solve(camera)
        XCTAssertEqual(dragged.yawDeg, 325, accuracy: 1.0e-9)
        XCTAssertEqual(elevationDeg(dragged, over: aircraft), rest + 10, accuracy: 0.01)
        XCTAssertEqual(try screen(aircraft, dragged, tablet).y, 0.66, accuracy: 0.01, "the aircraft keeps its place while the eye orbits")

        camera.drag(dxPt: 0, dyPt: 100_000, nowS: 101)
        let top = try solve(camera)
        XCTAssertEqual(elevationDeg(top, over: aircraft), 80, accuracy: 0.01, "never steeper than 80 degrees")
        XCTAssertEqual(try screen(aircraft, top, tablet).y, 0.66, accuracy: 0.01)
        camera.drag(dxPt: 0, dyPt: -200_000, nowS: 102)
        let bottom = try solve(camera)
        XCTAssertEqual(elevationDeg(bottom, over: aircraft), 8, accuracy: 0.01, "never flatter than 8 degrees")
        XCTAssertEqual(try screen(aircraft, bottom, tablet).y, 0.66, accuracy: 0.01)
        XCTAssertLessThanOrEqual(abs(camera.elevationOffsetDeg), Flight3DLimits.maxElevationDeg - Flight3DLimits.minElevationDeg,
                                 "a drag against the stop stores up no more than one sweep back")

        // From above as well.
        camera.toggleMode()
        XCTAssertEqual(elevationDeg(try solve(camera), over: aircraft), 8, accuracy: 0.01)
        camera.drag(dxPt: 0, dyPt: 100_000, nowS: 103)
        XCTAssertEqual(elevationDeg(try solve(camera), over: aircraft), 80, accuracy: 0.01)
    }

    func testOrbitReturnsAfterTenSeconds() throws {
        var camera = Flight3DCamera()
        camera.drag(dxPt: 100, dyPt: 40, nowS: 99)
        camera.endDrag(nowS: 100)
        XCTAssertEqual(camera.lastTouchAtS, 100, "the wait starts when the finger lifts")
        for tick in 1 ... 99 {
            let nowS = 100 + 0.1 * Double(tick)
            camera.advance(trackDeg: nil, speedKt: nil, dtS: 0.1, nowS: nowS)
            XCTAssertEqual(camera.yawOffsetDeg, -35, "held for ten seconds (t = \(nowS))")
            XCTAssertEqual(camera.elevationOffsetDeg, 10)
            XCTAssertFalse(camera.isAnimating(nowS: nowS), "nothing moves during the wait: the picture may sleep")
        }
        var lastYaw = -35.0, lastElevation = 10.0
        for tick in 100 ... 250 {
            let nowS = 100 + 0.1 * Double(tick)
            if camera.yawOffsetDeg != 0 || camera.elevationOffsetDeg != 0 {
                XCTAssertTrue(camera.isAnimating(nowS: nowS), "the return needs frames (t = \(nowS))")
            }
            camera.advance(trackDeg: nil, speedKt: nil, dtS: 0.1, nowS: nowS)
            XCTAssertGreaterThanOrEqual(camera.yawOffsetDeg, lastYaw)
            XCTAssertLessThanOrEqual(camera.yawOffsetDeg, 0)
            XCTAssertLessThanOrEqual(camera.elevationOffsetDeg, lastElevation)
            XCTAssertGreaterThanOrEqual(camera.elevationOffsetDeg, 0)
            if tick == 108 {
                XCTAssertEqual(camera.yawOffsetDeg, -35 * exp(-1), accuracy: 0.4, "eased with a 0.8 s constant")
                XCTAssertEqual(camera.elevationOffsetDeg, 10 * exp(-1), accuracy: 0.2)
            }
            lastYaw = camera.yawOffsetDeg
            lastElevation = camera.elevationOffsetDeg
        }
        XCTAssertEqual(camera.yawOffsetDeg, 0, "back behind the aircraft, exactly")
        XCTAssertEqual(camera.elevationOffsetDeg, 0)
        XCTAssertFalse(camera.isAnimating(nowS: 125))

        // A touch during the wait starts it again.
        var touched = Flight3DCamera()
        touched.drag(dxPt: 100, dyPt: 0, nowS: 100)
        touched.drag(dxPt: 10, dyPt: 0, nowS: 108)
        touched.advance(trackDeg: nil, speedKt: nil, dtS: 0.1, nowS: 112)
        XCTAssertEqual(touched.yawOffsetDeg, -38.5, accuracy: 1.0e-9)
        touched.advance(trackDeg: nil, speedKt: nil, dtS: 0.1, nowS: 118.1)
        touched.advance(trackDeg: nil, speedKt: nil, dtS: 0.1, nowS: 118.2)
        XCTAssertGreaterThan(touched.yawOffsetDeg, -38.5)

        // Woken late, after a long sleep: the return has run for the time since it was due, not for the whole sleep.
        var late = Flight3DCamera()
        late.drag(dxPt: 100, dyPt: 0, nowS: 100)
        late.advance(trackDeg: nil, speedKt: nil, dtS: 10.4, nowS: 110.4)
        XCTAssertEqual(late.yawOffsetDeg, -35 * exp(-0.4 / 0.8), accuracy: 0.01)
    }

    func testNextTimedChangeIsOrbitReturnTime() throws {
        var camera = Flight3DCamera()
        XCTAssertNil(camera.nextTimedChangeS(nowS: 100), "no orbit: nothing to wait for")
        camera.drag(dxPt: 20, dyPt: 0, nowS: 100)
        XCTAssertEqual(camera.nextTimedChangeS(nowS: 100), 110)
        XCTAssertEqual(camera.nextTimedChangeS(nowS: 109.99), 110)
        XCTAssertNil(camera.nextTimedChangeS(nowS: 110), "the time has come: the return is animation now, not a wait")
        XCTAssertTrue(camera.isAnimating(nowS: 110))
        XCTAssertNil(camera.nextTimedChangeS(nowS: 111), "while the time is past")

        camera.endDrag(nowS: 104)
        XCTAssertEqual(camera.nextTimedChangeS(nowS: 105), 114, "counted from the last touch")
        camera.drag(dxPt: 0, dyPt: 30, nowS: 106)
        XCTAssertEqual(camera.nextTimedChangeS(nowS: 106), 116)

        // Dragged back to exactly no offset: nothing to return.
        var undone = Flight3DCamera()
        undone.drag(dxPt: 20, dyPt: 8, nowS: 100)
        undone.drag(dxPt: -20, dyPt: -8, nowS: 101)
        XCTAssertEqual(undone.yawOffsetDeg, 0)
        XCTAssertEqual(undone.elevationOffsetDeg, 0)
        XCTAssertNil(undone.nextTimedChangeS(nowS: 102))

        // After the return the offsets are zero and there is nothing more to wait for.
        for tick in 0 ... 100 { camera.advance(trackDeg: nil, speedKt: nil, dtS: 0.1, nowS: 116 + 0.1 * Double(tick)) }
        XCTAssertEqual(camera.yawOffsetDeg, 0)
        XCTAssertEqual(camera.elevationOffsetDeg, 0)
        XCTAssertNil(camera.nextTimedChangeS(nowS: 126))
        XCTAssertNil(camera.nextTimedChangeS(nowS: 100), "even asked about the past")
    }

    func testEyeNeverUnderSurfaceAndAircraftNotMoved() throws {
        // Open air: the eye is where the tether puts it.
        var camera = Flight3DCamera()
        camera.followedTrackDeg = 60
        let free = try solve(camera)
        let elevation = elevationDeg(free, over: aircraft) * Double.pi / 180
        let tetherM = 0.12 * 10 * mPerNm
        let back = Flight3DLocalFrame.direction(trueDeg: 60).scaled(-tetherM * cos(elevation))
        XCTAssertLessThan((free.eye - (aircraft + back + F3Vec3(x: 0, y: 0, z: tetherM * sin(elevation)))).length, 1.0e-6)
        XCTAssertEqual(free.distanceM, tetherM, accuracy: 1.0e-6)

        // An aircraft in a valley of a 3,000 m plateau (under the model): the eye is lifted clear of the plateau.
        let plateau = Self.plateau
        let low = F3Vec3(x: 1_200, y: -800, z: 0)
        camera.rangeNm = 5
        for mode in [Flight3DCameraMode.chase, .above] {
            camera.mode = mode
            let lifted = try solve(camera, ownship: low, surface: plateau)
            let groundM = try XCTUnwrap(plateau.heightM(x: lifted.eye.x, y: lifted.eye.y))
            XCTAssertEqual(lifted.eye.z, groundM + Flight3DLimits.minEyeClearanceM, accuracy: 1.0e-6, "\(mode): 30 m over the surface")
            // The aircraft was not moved: it is still at its own position, and still at its place on screen.
            let own = try screen(low, lifted, tablet)
            XCTAssertEqual(own.y, mode == .chase ? 0.66 : 0.50, accuracy: 0.01, "\(mode): the raised eye is re-aimed at the aircraft")
            XCTAssertEqual(own.x, 0.5, accuracy: 1.0e-6)
            XCTAssertEqual(lifted.distanceM, (lifted.eye - low).length, accuracy: 1.0e-9)
            XCTAssertGreaterThan(lifted.distanceM, (mode == .chase ? 0.12 : 0.35) * 5 * mPerNm, "further away than the tether")
            XCTAssertLessThanOrEqual(abs(lifted.pitchDownDeg), 89)
        }

        // Rough ground, every direction, every range, a dragged orbit: never under it.
        let rough = Self.rough
        camera.mode = .chase
        for step in 0 ..< 72 {
            camera.followedTrackDeg = Double(step) * 5
            camera.rangeNm = Flight3DLimits.rangeStepsNm[step % 3]
            camera.elevationOffsetDeg = Double(step % 7) * 10 - 30
            camera.yawOffsetDeg = Double(step % 5) * 40 - 80
            let ownship = F3Vec3(x: Double(step) * 700 - 20_000, y: 9_000 - Double(step) * 300, z: Double(step % 4) * 400)
            let solution = try solve(camera, ownship: ownship, surface: rough)
            let groundM = rough.heightM(x: solution.eye.x, y: solution.eye.y) ?? rough.lowestM
            XCTAssertGreaterThanOrEqual(solution.eye.z, groundM + Flight3DLimits.minEyeClearanceM - 1.0e-6, "step \(step)")
            XCTAssertEqual(solution.distanceM, (solution.eye - ownship).length, accuracy: 1.0e-9)
            XCTAssertNotNil(tablet.point(solution.viewProjection.transform(ownship)), "the aircraft is on screen (step \(step))")
        }

        // Off the block there is no surface: the block's lowest ground stands in.
        camera = Flight3DCamera()
        let away = F3Vec3(x: 300_000, y: 0, z: rough.lowestM - 2_000)
        let solution = try solve(camera, ownship: away, surface: rough)
        XCTAssertNil(rough.heightM(x: solution.eye.x, y: solution.eye.y))
        XCTAssertEqual(solution.eye.z, rough.lowestM + Flight3DLimits.minEyeClearanceM, accuracy: 1.0e-6)
    }

    func testNearTiedToDistanceWithinBounds() throws {
        var camera = Flight3DCamera()
        var nears: [Double] = []
        for mode in [Flight3DCameraMode.chase, .above] {
            for rangeNm in Flight3DLimits.rangeStepsNm {
                camera.mode = mode
                camera.rangeNm = rangeNm
                let solution = try solve(camera)
                XCTAssertEqual(solution.distanceM, (solution.eye - aircraft).length, accuracy: 1.0e-9)
                XCTAssertEqual(solution.nearM, min(max(0.05 * solution.distanceM, 5), 100), accuracy: 1.0e-9,
                               "5 % of the way to the aircraft, within 5...100 m (\(mode), \(rangeNm) NM)")
                XCTAssertTrue(solution.nearM >= Flight3DLimits.nearMinM && solution.nearM <= Flight3DLimits.nearMaxM)
                XCTAssertLessThan(solution.nearM, solution.distanceM, "the aircraft is never in front of the near plane")
                XCTAssertEqual(solution.farM, 200_000)
                nears.append(solution.nearM)
            }
        }
        XCTAssertEqual(nears[0], 0.05 * 0.12 * 5 * mPerNm, accuracy: 1.0e-6, "chase at 5 NM: 55.6 m, inside the bounds")
        XCTAssertEqual(nears[2], 100, "chase at 20 NM: capped")
        XCTAssertEqual(nears[5], 100)

        // The tether never shrinks under half a mile, so the near plane never comes closer than 5 % of that.
        camera.mode = .chase
        camera.rangeNm = 1
        let close = try solve(camera)
        XCTAssertEqual(close.distanceM, Flight3DLimits.chaseMinTetherNm * mPerNm, accuracy: 1.0e-6)
        XCTAssertEqual(close.nearM, 0.05 * 0.5 * mPerNm, accuracy: 1.0e-6)
    }

    func testLeftOfTrackIsLeftOnScreen() throws {
        var camera = Flight3DCamera()
        for mode in [Flight3DCameraMode.chase, .above] {
            camera.mode = mode
            for track in [0.0, 90, 225, 359] {
                camera.followedTrackDeg = track
                let solution = try solve(camera)
                let left = aircraft + Flight3DLocalFrame.direction(trueDeg: track - 90).scaled(mPerNm)
                let right = aircraft + Flight3DLocalFrame.direction(trueDeg: track + 90).scaled(mPerNm)
                let leftAt = try XCTUnwrap(tablet.point(solution.viewProjection.transform(left)))
                let rightAt = try XCTUnwrap(tablet.point(solution.viewProjection.transform(right)))
                XCTAssertLessThan(leftAt.xPt, tablet.widthPt / 2, "1 NM left of track \(track) is left of centre (\(mode))")
                XCTAssertGreaterThan(rightAt.xPt, tablet.widthPt / 2, "and 1 NM right is right of centre: the picture is not mirrored")
                XCTAssertEqual(leftAt.xPt + rightAt.xPt, tablet.widthPt, accuracy: 1.0e-6)
                let ahead = aircraft + Flight3DLocalFrame.direction(trueDeg: track).scaled(mPerNm)
                XCTAssertLessThan(try screen(ahead, solution, tablet).y, try screen(aircraft, solution, tablet).y, "ahead is up")
            }
        }
        // East is the point on the right when the track is north: the world is not mirrored either.
        camera.mode = .chase
        camera.followedTrackDeg = 0
        let solution = try solve(camera)
        XCTAssertGreaterThan(try screen(aircraft + F3Vec3(x: 1_852, y: 0, z: 0), solution, tablet).x, 0.5)
    }
}
