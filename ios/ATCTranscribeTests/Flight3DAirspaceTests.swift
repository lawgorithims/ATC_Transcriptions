import XCTest
@testable import ATCTranscribe

/// Airspace volumes of the 3D view: limits turned into heights, footprints stood up as walls and caps, and
/// the outlines kept for the ribbons.
///
/// A volume in the wrong place is the same faint colour as one in the right place, so nothing here is judged
/// by "some triangles came back". The tests ask the mesh itself: which way each wall faces, whether a cap can
/// be seen from both sides, what alpha a vertex carries at which height, and where every rim point stands
/// against the drawn ground. Four promises carry the weight:
///
/// 1. A volume is never lost to a limit that cannot be resolved. It is drawn from the surface up with an
///    open top, and its label ends " ?".
/// 2. A limit above ground is an outer envelope: the floor from the lowest ground under the footprint, the
///    ceiling from the highest.
/// 3. Every volume has an outline that is not under the ground, with or without a fill.
/// 4. Only a cap drops a volume, and then the least restrictive and the farthest go first, and are counted.
///
/// Synthetic scenes stand on a small made-up terrain block; `testRealScenesWithinCaps` builds the bundled
/// table over the bundled grid and skips when they are not on this machine.
final class Flight3DAirspaceTests: XCTestCase {

    // MARK: Fixtures

    private struct Vertex {
        let p: F3Vec3
        let color: Flight3DColor
        let aux: Float
    }

    private struct Dice: RandomNumberGenerator {                         // SplitMix64: seeded, so a failure repeats
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private struct Triangle {
        let a: Vertex, b: Vertex, c: Vertex
        /// A cap triangle: all three corners at one height.
        var isFlat: Bool { a.p.z == b.p.z && b.p.z == c.p.z }
        /// (b - a) x (c - a): it points at the viewer who sees a, b, c counter-clockwise, the front side.
        var normal: F3Vec3 { (b.p - a.p).cross(c.p - a.p) }
        var centre: F3Vec3 { (a.p + b.p + c.p).scaled(1.0 / 3) }
        /// Positive when counter-clockwise seen from above.
        var areaFromAboveM2: Double { normal.z / 2 }
        var corners: [Vertex] { [a, b, c] }
    }

    private static let grid = Flight3DTestSupport.bundledGrid
    private static let feet = Flight3DGeo.metersPerFoot
    /// The scene top of an aircraft below 12,000 ft.
    private static let topM = Flight3DLimits.sceneTopFloorFt * Flight3DGeo.metersPerFoot
    private static let kdca = F3Coord(latDeg: 38.8512, lonDeg: -77.0402)
    private let day = Flight3DPalette.make(.day)

    /// A terrain block of 2 x `half` cells a side on the bundled grid's lattice, anchored at 40 N, 115 W
    /// (about 57 km by 74 km for the default). `heightM` is asked by LOCAL row and column: (0, 0) is the
    /// north-west cell, rows grow south and columns east; nil is a cell without data.
    private func makeSurface(half: Int = 20, heightM: (_ row: Int, _ col: Int) -> Double? = { _, _ in 0 }) -> Flight3DTerrainSurface {
        let cornerRow = 600, cornerCol = 600
        let plan = Flight3DTerrainPlan(
            anchor: F3Coord(latDeg: Self.grid.latMaxDeg - Double(cornerRow) / Self.grid.cellsPerDegree,
                            lonDeg: Self.grid.lonMinDeg + Double(cornerCol) / Self.grid.cellsPerDegree),
            cornerRow: cornerRow, cornerCol: cornerCol, halfRows: half, halfCols: half,
            readRowStart: cornerRow - half - 1, readColStart: cornerCol - half - 1,
            readRows: 2 * half + 2, readCols: 2 * half + 2)
        let window = Flight3DTestSupport.syntheticWindow(plan: plan, grid: Self.grid) { row, col in
            heightM(row - (cornerRow - half), col - (cornerCol - half))
        }
        return Flight3DTerrainBuilder.surface(window: window, plan: plan)
    }

    private func pt(_ x: Double, _ y: Double) -> F3Point2 { F3Point2(x: x, y: y) }

    /// Counter-clockwise.
    private func box(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> [F3Point2] {
        [pt(x0, y0), pt(x1, y0), pt(x1, y1), pt(x0, y1)]
    }

    /// Counter-clockwise, `count` points.
    private func circle(x: Double, y: Double, radiusM: Double, count: Int) -> [F3Point2] {
        (0 ..< count).map { k in
            let angle = 2 * Double.pi * Double(k) / Double(count)
            return pt(x + radiusM * cos(angle), y + radiusM * sin(angle))
        }
    }

    /// A rectangle that covers cells `rows` x `cols` of the surface and no other, a metre inside their outer
    /// edges so that each corner lies in one of those cells.
    private func cellBox(_ surface: Flight3DTerrainSurface, rows: ClosedRange<Int>, cols: ClosedRange<Int>) -> [F3Point2] {
        box(surface.westX + Double(cols.lowerBound) * surface.cellEastM + 1,
            surface.northY - Double(rows.upperBound + 1) * surface.cellNorthM + 1,
            surface.westX + Double(cols.upperBound + 1) * surface.cellEastM - 1,
            surface.northY - Double(rows.lowerBound) * surface.cellNorthM - 1)
    }

    /// A volume whose rings are given in the scene's own metres, as the bridge would offer it.
    private func volume(_ id: String, _ cls: Flight3DAirspaceClass = .b, rings: [[F3Point2]],
                        floor: Flight3DLimit = .surface, ceiling: Flight3DLimit = .msl(ft: 10_000),
                        upcoming: Bool = false, on surface: Flight3DTerrainSurface) -> Flight3DVolumeInput {
        Flight3DVolumeInput(id: id, cls: cls, name: id.uppercased(), limitsText: "100/SFC",
                            rings: rings.map { ring in ring.map { surface.frame.coord(x: $0.x, y: $0.y) } },
                            floor: floor, ceiling: ceiling, isLive: cls == .tfr, isUpcoming: upcoming)
    }

    private func build(_ volumes: [Flight3DVolumeInput], on surface: Flight3DTerrainSurface,
                       palette: Flight3DPalette? = nil) -> Flight3DAirspaceResult {
        Flight3DAirspaceBuilder.build(volumes: volumes, surface: surface, sceneTopM: Self.topM, palette: palette ?? day)
    }

    private func resolve(_ floor: Flight3DLimit, _ ceiling: Flight3DLimit, terrain: (lowestM: Double, highestM: Double)?,
                         sceneFloorM: Double = -50) -> Flight3DResolvedLimits {
        Flight3DAirspaceBuilder.resolve(floor: floor, ceiling: ceiling, terrain: terrain, sceneFloorM: sceneFloorM,
                                        sceneTopM: Self.topM)
    }

    private func vertex(_ mesh: Flight3DMesh, _ n: Int) -> Vertex {
        let at = n * Flight3DLimits.vertexFloats
        let v = mesh.vertices
        return Vertex(p: F3Vec3(x: Double(v[at]), y: Double(v[at + 1]), z: Double(v[at + 2])),
                      color: Flight3DColor(r: v[at + 3], g: v[at + 4], b: v[at + 5], a: v[at + 6]), aux: v[at + 7])
    }

    /// The vertex numbers of each triangle of a volume's fill.
    private func triples(of volume: Flight3DVolume, in mesh: Flight3DMesh) -> [[Int]] {
        guard volume.indexCount % 3 == 0, volume.indexStart >= 0,
              volume.indexStart + volume.indexCount <= mesh.indices.count else {
            XCTFail("the fill range of \(volume.id) is not whole triangles inside the mesh")
            return []
        }
        return stride(from: volume.indexStart, to: volume.indexStart + volume.indexCount, by: 3).map { k in
            [Int(mesh.indices[k]), Int(mesh.indices[k + 1]), Int(mesh.indices[k + 2])]
        }
    }

    private func triangles(of volume: Flight3DVolume, in mesh: Flight3DMesh) -> [Triangle] {
        triples(of: volume, in: mesh).compactMap { t in
            guard t.allSatisfy({ $0 < mesh.vertexCount }) else {
                XCTFail("\(volume.id) indexes a vertex the mesh does not have")
                return nil
            }
            return Triangle(a: vertex(mesh, t[0]), b: vertex(mesh, t[1]), c: vertex(mesh, t[2]))
        }
    }

    /// The closed rims of volume `index`, in stored order.
    private func rims(of index: Int, in result: Flight3DAirspaceResult) -> [[F3Vec3]] {
        result.rims.filter { $0.volume == index }.map { Array(result.rimPoints[$0.start ..< $0.start + $0.count]) }
    }

    private func assertLimits(_ got: Flight3DResolvedLimits, _ want: Flight3DResolvedLimits, _ what: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(got.floorM, want.floorM, accuracy: 1e-6, "floor, \(what)", file: file, line: line)
        XCTAssertEqual(got.ceilingM, want.ceilingM, accuracy: 1e-6, "ceiling, \(what)", file: file, line: line)
        XCTAssertEqual([got.hasFloorCap, got.hasCeilingCap, got.openTop, got.questionable],
                       [want.hasFloorCap, want.hasCeilingCap, want.openTop, want.questionable],
                       "floor cap, ceiling cap, open top, questionable: \(what)", file: file, line: line)
    }

    private func areaM2(_ ring: [F3Point2]) -> Double { abs(Flight3DPolygon.signedAreaM2(ring)) }

    private func nearestM(_ ring: [F3Point2]) -> Double {
        ring.map { ($0.x * $0.x + $0.y * $0.y).squareRoot() }.min() ?? .infinity
    }

    /// The order the builder must keep volumes in: most restrictive class first, then nearest first.
    private func keepOrder(_ rings: [[F3Point2]], _ classes: [Flight3DAirspaceClass]) -> [Int] {
        rings.indices.sorted { a, b in
            (classes[a].safetyRank, nearestM(rings[a]), a) < (classes[b].safetyRank, nearestM(rings[b]), b)
        }
    }

    // MARK: Limits

    func testResolveEveryLimitPair() {
        let terrain = (lowestM: 300.0, highestM: 900.0)
        let topM = Self.topM
        func slab(_ floorM: Double, _ ceilingM: Double, floorCap: Bool, doubt: Bool = false) -> Flight3DResolvedLimits {
            Flight3DResolvedLimits(floorM: floorM, ceilingM: ceilingM, hasFloorCap: floorCap, hasCeilingCap: true,
                                   openTop: false, questionable: doubt)
        }
        func open(_ floorM: Double, floorCap: Bool, doubt: Bool = false) -> Flight3DResolvedLimits {
            Flight3DResolvedLimits(floorM: floorM, ceilingM: topM, hasFloorCap: floorCap, hasCeilingCap: false,
                                   openTop: true, questionable: doubt)
        }
        // Surface floor with an open top, in doubt: what every limit that cannot be resolved becomes.
        let fallback = open(-50, floorCap: false, doubt: true)
        let sfc = Flight3DLimit.surface, unl = Flight3DLimit.unlimited, mis = Flight3DLimit.missing
        // Floors: 2,000 ft = 609.6 m; 500 ft over the lowest ground = 300 + 152.4.
        let mslLo = Flight3DLimit.msl(ft: 2_000), aglLo = Flight3DLimit.agl(ft: 500), unkLo = Flight3DLimit.unknownReference(ft: 1_500)
        // Ceilings: 10,000 ft = 3,048 m; 3,000 ft over the highest ground = 900 + 914.4; 4,000 ft of unknown
        // reference = the higher of 1,219.2 and 900 + 1,219.2.
        let mslHi = Flight3DLimit.msl(ft: 10_000), aglHi = Flight3DLimit.agl(ft: 3_000), unkHi = Flight3DLimit.unknownReference(ft: 4_000)

        let rows: [(floor: Flight3DLimit, ceiling: Flight3DLimit, want: Flight3DResolvedLimits)] = [
            (sfc, mslHi, slab(-50, 3_048, floorCap: false)),
            (sfc, aglHi, slab(-50, 1_814.4, floorCap: false)),
            (sfc, unkHi, slab(-50, 2_119.2, floorCap: false, doubt: true)),
            (sfc, unl, open(-50, floorCap: false)),
            (sfc, mis, open(-50, floorCap: false, doubt: true)),
            (sfc, sfc, fallback),

            (mslLo, mslHi, slab(609.6, 3_048, floorCap: true)),
            (mslLo, aglHi, slab(609.6, 1_814.4, floorCap: true)),
            (mslLo, unkHi, slab(609.6, 2_119.2, floorCap: true, doubt: true)),
            (mslLo, unl, open(609.6, floorCap: true)),
            (mslLo, mis, open(609.6, floorCap: true, doubt: true)),
            (mslLo, sfc, fallback),

            (aglLo, mslHi, slab(452.4, 3_048, floorCap: true)),
            (aglLo, aglHi, slab(452.4, 1_814.4, floorCap: true)),
            (aglLo, unkHi, slab(452.4, 2_119.2, floorCap: true, doubt: true)),
            (aglLo, unl, open(452.4, floorCap: true)),
            (aglLo, mis, open(452.4, floorCap: true, doubt: true)),
            (aglLo, sfc, fallback),

            (unkLo, mslHi, slab(-50, 3_048, floorCap: false, doubt: true)),
            (unkLo, aglHi, slab(-50, 1_814.4, floorCap: false, doubt: true)),
            (unkLo, unkHi, slab(-50, 2_119.2, floorCap: false, doubt: true)),
            (unkLo, unl, open(-50, floorCap: false, doubt: true)),
            (unkLo, mis, open(-50, floorCap: false, doubt: true)),
            (unkLo, sfc, fallback),

            (unl, mslHi, slab(-50, 3_048, floorCap: false, doubt: true)),
            (unl, aglHi, slab(-50, 1_814.4, floorCap: false, doubt: true)),
            (unl, unkHi, slab(-50, 2_119.2, floorCap: false, doubt: true)),
            (unl, unl, open(-50, floorCap: false, doubt: true)),
            (unl, mis, open(-50, floorCap: false, doubt: true)),
            (unl, sfc, fallback),

            (mis, mslHi, slab(-50, 3_048, floorCap: false, doubt: true)),
            (mis, aglHi, slab(-50, 1_814.4, floorCap: false, doubt: true)),
            (mis, unkHi, slab(-50, 2_119.2, floorCap: false, doubt: true)),
            (mis, unl, open(-50, floorCap: false, doubt: true)),
            (mis, mis, open(-50, floorCap: false, doubt: true)),
            (mis, sfc, fallback),
        ]
        XCTAssertEqual(rows.count, 36, "six kinds of floor by six kinds of ceiling")

        func isAboveGround(_ limit: Flight3DLimit) -> Bool { if case .agl = limit { return true } else { return false } }
        func isUnknown(_ limit: Flight3DLimit) -> Bool { if case .unknownReference = limit { return true } else { return false } }
        for row in rows {
            let what = "\(row.floor) under \(row.ceiling)"
            let got = resolve(row.floor, row.ceiling, terrain: terrain)
            assertLimits(got, row.want, what)
            XCTAssertNotEqual(got.openTop, got.hasCeilingCap, "a top is open or capped: \(what)")
            if got.openTop { XCTAssertEqual(got.ceilingM, topM, "an open top is the scene top: \(what)") }

            // With no terrain under the footprint, a limit that is measured from the ground cannot be
            // resolved. A floor of unknown reference is already drawn from the surface and needs none.
            let needsGround = isAboveGround(row.floor) || isAboveGround(row.ceiling) || isUnknown(row.ceiling)
            assertLimits(resolve(row.floor, row.ceiling, terrain: nil), needsGround ? fallback : row.want,
                         "no terrain, \(what)")
        }

        // The scene top cuts a ceiling without putting it in doubt.
        for ft in [18_000.0, 60_000.0] {
            assertLimits(resolve(mslLo, .msl(ft: ft), terrain: terrain), open(609.6, floorCap: true), "ceiling at \(ft) ft")
        }
        assertLimits(resolve(sfc, .msl(ft: 17_999), terrain: terrain), slab(-50, 17_999 * Self.feet, floorCap: false),
                     "a ceiling just under the scene top is still a ceiling")
        // Ground below sea level: the sea-level reading of an unknown reference is then the higher one.
        assertLimits(resolve(sfc, .unknownReference(ft: 400), terrain: (lowestM: -80, highestM: -60), sceneFloorM: -130),
                     slab(-130, 121.92, floorCap: false, doubt: true), "unknown reference over ground below sea level")
        // The scene floor is whatever the caller says it is.
        assertLimits(resolve(sfc, unl, terrain: nil, sceneFloorM: 1_234), open(1_234, floorCap: false), "scene floor")
    }

    func testAglFloorUsesLowestAndCeilingUsesHighestTerrain() throws {
        // Ground that rises 50 m with every column to the east: the footprint stands on a slope.
        let surface = makeSurface { _, col in 200 + 50 * Double(col) }
        let ring = cellBox(surface, rows: 10 ... 13, cols: 10 ... 13)
        let result = build([volume("shelf", .c, rings: [ring], floor: .agl(ft: 500), ceiling: .agl(ft: 2_000), on: surface)],
                           on: surface)
        let limits = try XCTUnwrap(result.volumes.first).limits

        // Lowest RAW cell under the footprint: column 10. Highest drawn corner: the east corners of column 13,
        // which are as high as column 14.
        XCTAssertEqual(limits.floorM, 700 + 500 * Self.feet, accuracy: 1e-6)
        XCTAssertEqual(limits.ceilingM, 900 + 2_000 * Self.feet, accuracy: 1e-6)
        let extremes = try XCTUnwrap(surface.extremesM(ring: ring))
        XCTAssertEqual(limits.floorM, extremes.lowestM + 500 * Self.feet, accuracy: 1e-6, "the floor is measured from the LOWEST")
        XCTAssertEqual(limits.ceilingM, extremes.highestM + 2_000 * Self.feet, accuracy: 1e-6, "the ceiling from the HIGHEST")
        XCTAssertEqual([limits.hasFloorCap, limits.hasCeilingCap, limits.openTop, limits.questionable], [true, true, false, false])

        // The outer envelope, checked against the ground itself: nowhere under the footprint is the drawn
        // floor more than 500 ft above the surface, or the drawn ceiling less than 2,000 ft above it.
        for row in 10 ... 13 {
            for col in 10 ... 13 {
                let x = surface.westX + (Double(col) + 0.5) * surface.cellEastM
                let y = surface.northY - (Double(row) + 0.5) * surface.cellNorthM
                let groundM = try XCTUnwrap(surface.heightM(x: x, y: y))
                XCTAssertLessThanOrEqual(limits.floorM, groundM + 500 * Self.feet + 1e-6, "cell \(row), \(col)")
                XCTAssertGreaterThanOrEqual(limits.ceilingM, groundM + 2_000 * Self.feet - 1e-6, "cell \(row), \(col)")
            }
        }
        // On a slope the two references differ; had both limits used one of them the volume would be thinner.
        XCTAssertGreaterThan(limits.ceilingM - limits.floorM, 1_500 * Self.feet + 199)
    }

    func testUnknownReferenceFourHundredFeetOverSevenThousandFootTerrainIsDrawnWithQuestionMark() throws {
        let groundM = 2_134.0                                              // 7,000 ft
        let surface = makeSurface { _, _ in groundM }
        let ring = box(-4_000, 6_000, 4_000, 12_000)
        let result = build([volume("tfr 1/2345", .tfr, rings: [ring], floor: .surface, ceiling: .unknownReference(ft: 400),
                                   on: surface)], on: surface)
        XCTAssertEqual(result.volumes.count, 1, "the volume is drawn, not dropped")
        let drawn = try XCTUnwrap(result.volumes.first)

        XCTAssertEqual(drawn.limits.ceilingM, groundM + 121.92, accuracy: 0.01, "400 ft over the highest terrain")
        XCTAssertEqual(drawn.limits.floorM, groundM - Flight3DLimits.surfaceFloorBelowLowestM, accuracy: 1e-6, "floor at the surface")
        XCTAssertFalse(drawn.limits.hasFloorCap)
        XCTAssertTrue(drawn.limits.hasCeilingCap)
        XCTAssertTrue(drawn.limits.questionable)
        XCTAssertTrue(drawn.label.hasSuffix(" ?"), drawn.label)
        XCTAssertGreaterThan(drawn.indexCount, 0, "it has a fill")

        // Read as a sea-level altitude the ceiling would be 2 km under this ground and nothing would show.
        // As drawn, the ceiling cap and the top rim stand clear of the surface.
        let flat = triangles(of: drawn, in: result.mesh).filter(\.isFlat)
        XCTAssertFalse(flat.isEmpty, "a ceiling cap")
        XCTAssertTrue(flat.allSatisfy { $0.a.p.z > groundM + 100 })
        let top = try XCTUnwrap(rims(of: 0, in: result).first)
        XCTAssertTrue(top.allSatisfy { abs($0.z - (groundM + 121.92)) < 0.01 }, "the first rim is the top rim")
    }

    func testNoTerrainUnderFootprintFallsBackNotDropped() throws {
        // Data in the west half of the block only.
        let surface = makeSurface { _, col in col < 20 ? 500 : nil }
        XCTAssertTrue(surface.hasAnyData && surface.hasMissingData)
        let east = cellBox(surface, rows: 10 ... 14, cols: 26 ... 32), west = cellBox(surface, rows: 10 ... 14, cols: 4 ... 10)
        XCTAssertNil(surface.extremesM(ring: east), "no terrain under this footprint")
        let result = build([
            volume("east", .r, rings: [east], floor: .agl(ft: 500), ceiling: .agl(ft: 3_000), on: surface),
            volume("west", .r, rings: [west], floor: .agl(ft: 500), ceiling: .agl(ft: 3_000), on: surface),
            volume("sea-level limits", .r, rings: [east], floor: .msl(ft: 3_000), ceiling: .msl(ft: 9_000), on: surface),
        ], on: surface)
        XCTAssertEqual(result.requested, 3)
        XCTAssertEqual(result.volumes.map(\.id).sorted(), ["east", "sea-level limits", "west"], "none is dropped")

        let fallback = Flight3DResolvedLimits(floorM: 500 - Flight3DLimits.surfaceFloorBelowLowestM, ceilingM: Self.topM,
                                              hasFloorCap: false, hasCeilingCap: false, openTop: true, questionable: true)
        let eastIndex = try XCTUnwrap(result.volumes.firstIndex { $0.id == "east" })
        let eastVolume = result.volumes[eastIndex]
        assertLimits(eastVolume.limits, fallback, "limits above ground with no ground under them")
        XCTAssertTrue(eastVolume.label.hasSuffix(" ?"), eastVolume.label)
        let walls = triangles(of: eastVolume, in: result.mesh)
        XCTAssertEqual(walls.count, 8, "four walls")
        XCTAssertTrue(walls.allSatisfy { !$0.isFlat }, "and no cap")
        // Its one rim is a ground rim, and where the surface has no height that is the scene's lowest.
        let eastRims = rims(of: eastIndex, in: result)
        XCTAssertEqual(eastRims.count, 1)
        XCTAssertTrue(eastRims[0].allSatisfy { abs($0.z - (500 + Flight3DLimits.rimLiftMinM)) < 1e-6 })

        let westVolume = try XCTUnwrap(result.volumes.first { $0.id == "west" })
        XCTAssertFalse(westVolume.limits.questionable, "the same limits over terrain resolve")
        XCTAssertEqual(westVolume.limits.floorM, 500 + 500 * Self.feet, accuracy: 1e-6)
        let seaLevel = try XCTUnwrap(result.volumes.first { $0.id == "sea-level limits" })
        XCTAssertFalse(seaLevel.limits.questionable, "sea-level limits need no terrain")
        XCTAssertFalse(seaLevel.label.hasSuffix("?"), seaLevel.label)

        // A block with no data at all, and a footprint off the block.
        let empty = makeSurface { _, _ in nil }
        XCTAssertFalse(empty.hasAnyData)
        let offBlock = box(60_000, 0, 66_000, 6_000)
        let bare = build([volume("nowhere", .p, rings: [east], floor: .agl(ft: 500), ceiling: .agl(ft: 3_000), on: empty),
                          volume("off the block", .p, rings: [offBlock], floor: .surface, ceiling: .agl(ft: 3_000), on: empty)],
                         on: empty)
        XCTAssertEqual(bare.volumes.count, 2)
        for drawn in bare.volumes {
            assertLimits(drawn.limits, Flight3DResolvedLimits(floorM: -Flight3DLimits.surfaceFloorBelowLowestM, ceilingM: Self.topM,
                                                              hasFloorCap: false, hasCeilingCap: false, openTop: true,
                                                              questionable: true), drawn.id)
            XCTAssertGreaterThan(drawn.indexCount, 0, drawn.id)
            XCTAssertTrue(drawn.label.hasSuffix(" ?"), drawn.label)
        }
    }

    func testCeilingBelowFloorFallsBackNotDropped() throws {
        let surface = makeSurface { _, _ in 2_000 }
        let ring = box(-3_000, -3_000, 3_000, 3_000)
        let result = build([
            volume("upside down", .d, rings: [ring], floor: .msl(ft: 9_000), ceiling: .msl(ft: 8_000), on: surface),
            volume("no height", .d, rings: [ring], floor: .msl(ft: 9_000), ceiling: .msl(ft: 9_000), on: surface),
            // 1,000 ft over this ground is 7,562 ft: above the stated ceiling.
            volume("floor over ceiling once resolved", .d, rings: [ring], floor: .agl(ft: 1_000), ceiling: .msl(ft: 7_000), on: surface),
            // Under the whole terrain: a ceiling below the surface floor.
            volume("ceiling under the ground", .d, rings: [ring], floor: .surface, ceiling: .msl(ft: 3_000), on: surface),
        ], on: surface)
        XCTAssertEqual(result.volumes.count, 4, "none is dropped")
        let fallback = Flight3DResolvedLimits(floorM: 2_000 - Flight3DLimits.surfaceFloorBelowLowestM, ceilingM: Self.topM,
                                              hasFloorCap: false, hasCeilingCap: false, openTop: true, questionable: true)
        for drawn in result.volumes {
            assertLimits(drawn.limits, fallback, drawn.id)
            XCTAssertTrue(drawn.label.hasSuffix(" ?"), drawn.label)
            XCTAssertGreaterThan(drawn.indexCount, 0, "\(drawn.id) still has its walls")
            XCTAssertTrue(triangles(of: drawn, in: result.mesh).allSatisfy { !$0.isFlat }, "\(drawn.id) has no cap")
        }
    }

    /// The spec's rule order (cut the ceiling at the scene top, then "ceiling <= floor: fallback") would send
    /// every volume that BEGINS at or above the scene top to the fallback, and draw it from the surface up.
    /// The bundled table has 73 such areas (restricted and warning areas from FL180 up). Their limits are
    /// known; the scene just does not reach them.
    func testVolumeThatBeginsAtOrAboveTheSceneTopIsAnOutlineThereNotAFallback() throws {
        let topM = Self.topM
        let above = Flight3DResolvedLimits(floorM: topM, ceilingM: topM, hasFloorCap: true, hasCeilingCap: false,
                                           openTop: true, questionable: false)
        assertLimits(resolve(.msl(ft: 25_000), .msl(ft: 85_000), terrain: nil), above, "FL850/FL250")
        assertLimits(resolve(.msl(ft: 18_000), .unlimited, terrain: nil), above, "UNL/FL180, floor exactly at the scene top")
        var doubtful = above
        doubtful.questionable = true
        assertLimits(resolve(.msl(ft: 20_000), .missing, terrain: nil), doubtful, "a missing ceiling is still a doubt")
        XCTAssertEqual(resolve(.msl(ft: 20_000), .msl(ft: 19_000), terrain: nil).floorM, -50,
                       "a ceiling under its own floor is the fallback at any height")
        XCTAssertTrue(resolve(.msl(ft: 20_000), .msl(ft: 19_000), terrain: nil).questionable)

        let surface = makeSurface { _, col in 100 + 20 * Double(col) }
        let ring = box(-5_000, 2_000, 5_000, 9_000)
        let result = build([volume("r-4008", .r, rings: [ring], floor: .msl(ft: 25_000), ceiling: .msl(ft: 85_000), on: surface),
                            volume("r-4001", .r, rings: [ring], floor: .msl(ft: 2_000), ceiling: .msl(ft: 85_000), on: surface)],
                           on: surface)
        XCTAssertEqual(result.volumes.map(\.id), ["r-4008", "r-4001"])
        let high = result.volumes[0]
        assertLimits(high.limits, above, "built")
        XCTAssertEqual(high.label, "R-4008 100/SFC", "no question mark: nothing about it is in doubt")
        XCTAssertEqual(high.indexCount, 0, "nothing of it is inside the scene, so nothing is filled")
        let outline = rims(of: 0, in: result)
        XCTAssertEqual(outline.count, 1, "but it keeps an outline")
        XCTAssertTrue(outline[0].allSatisfy { $0.z == topM }, "at the top of the scene, where it begins or higher")
        XCTAssertEqual(high.labelAnchor.z, topM)
        XCTAssertEqual(high.centroid.z, topM)
        XCTAssertGreaterThan(result.volumes[1].indexCount, 0, "a volume that reaches into the scene is filled as ever")
        XCTAssertEqual(result.mesh.indices.count, result.volumes[1].indexCount)
    }

    // MARK: Fill

    func testUnlimitedTopHasZeroAlphaAndNoCapNoTopRim() throws {
        let surface = makeSurface()
        let ring = box(2_000, 2_000, 8_000, 7_000)
        let floorM = 3_000 * Self.feet
        let result = build([
            volume("unlimited", .b, rings: [ring], floor: .msl(ft: 3_000), ceiling: .unlimited, on: surface),
            volume("above the scene top", .b, rings: [ring], floor: .msl(ft: 3_000), ceiling: .msl(ft: 60_000), on: surface),
            volume("closed", .b, rings: [ring], floor: .msl(ft: 3_000), ceiling: .msl(ft: 9_000), on: surface),
        ], on: surface)
        XCTAssertEqual(result.volumes.map(\.id), ["unlimited", "above the scene top", "closed"])

        for index in 0 ... 1 {
            let drawn = result.volumes[index]
            XCTAssertTrue(drawn.limits.openTop, drawn.id)
            XCTAssertFalse(drawn.limits.questionable, "\(drawn.id): an open top is not a doubt")
            XCTAssertEqual(drawn.limits.ceilingM, Self.topM, drawn.id)
            let all = triangles(of: drawn, in: result.mesh)
            let walls = all.filter { !$0.isFlat }, caps = all.filter(\.isFlat)
            XCTAssertEqual(walls.count, 8, drawn.id)
            for corner in walls.flatMap(\.corners) {
                if abs(corner.p.z - Self.topM) < 0.01 {
                    XCTAssertEqual(corner.color.a, 0, "\(drawn.id): the wall has run out to nothing at the scene top")
                } else {
                    XCTAssertEqual(corner.p.z, floorM, accuracy: 0.01, "\(drawn.id): a wall corner is at the floor or the top")
                    XCTAssertEqual(corner.color.a, Flight3DLimits.wallAlpha, drawn.id)
                }
            }
            XCTAssertEqual(caps.count, 4, "\(drawn.id): the floor cap, two triangles in both windings")
            XCTAssertTrue(caps.allSatisfy { abs($0.a.p.z - floorM) < 0.01 }, "\(drawn.id): no cap at the scene top")
            let outline = rims(of: index, in: result)
            XCTAssertEqual(outline.count, 1, "\(drawn.id): one rim")
            XCTAssertTrue(outline[0].allSatisfy { abs($0.z - floorM) < 1e-6 }, "\(drawn.id): and it is the floor's, not a top rim")
            XCTAssertEqual(drawn.labelAnchor.z, floorM, accuracy: 1e-6, "\(drawn.id): the label goes to the rim there is")
        }

        let closed = result.volumes[2]
        let closedWalls = triangles(of: closed, in: result.mesh).filter { !$0.isFlat }
        XCTAssertTrue(closedWalls.flatMap(\.corners).allSatisfy { $0.color.a == Flight3DLimits.wallAlpha },
                      "a capped volume has the same wall alpha top and bottom")
        XCTAssertEqual(rims(of: 2, in: result).count, 2, "and a top rim as well")
    }

    func testWallsFaceOutward() throws {
        let surface = makeSurface()
        let hexagon = [pt(1_000, 1_000), pt(6_000, 500), pt(9_000, 4_000), pt(7_000, 8_000), pt(2_500, 9_000), pt(-500, 5_000)]
        XCTAssertGreaterThan(Flight3DPolygon.signedAreaM2(hexagon), 0, "given counter-clockwise")
        let centre = pt(4_200, 4_600)
        for (winding, ring) in [("counter-clockwise", hexagon), ("clockwise", Array(hexagon.reversed()))] {
            let result = build([volume("hexagon", .c, rings: [ring], floor: .msl(ft: 2_000), ceiling: .msl(ft: 6_000), on: surface)],
                               on: surface)
            let walls = triangles(of: try XCTUnwrap(result.volumes.first), in: result.mesh).filter { !$0.isFlat }
            XCTAssertEqual(walls.count, 12, "two triangles for each of six edges, \(winding) input")
            for wall in walls {
                let n = wall.normal
                XCTAssertLessThan(abs(n.z), 1e-3 * n.length, "a wall is vertical")
                let outward = n.x * (wall.centre.x - centre.x) + n.y * (wall.centre.y - centre.y)
                XCTAssertGreaterThan(outward, 0, "the front of a wall faces away from the volume, \(winding) input")
            }
        }

        // A hole's walls face into the hole: still away from the airspace itself.
        let outer = box(-6_000, -6_000, 6_000, 6_000), hole = box(-2_000, -1_000, 1_000, 2_000)
        for (winding, inner) in [("counter-clockwise", hole), ("clockwise", Array(hole.reversed()))] {
            let result = build([volume("ring", .c, rings: [outer, inner], floor: .msl(ft: 2_000), ceiling: .msl(ft: 6_000), on: surface)],
                               on: surface)
            let walls = triangles(of: try XCTUnwrap(result.volumes.first), in: result.mesh).filter { !$0.isFlat }
            XCTAssertEqual(walls.count, 16, "four outer edges and four hole edges")
            let holeWalls = walls.filter { abs($0.centre.x) < 2_500 && abs($0.centre.y) < 2_500 }
            XCTAssertEqual(holeWalls.count, 8)
            for wall in holeWalls {
                let towardHoleCentre = wall.normal.x * (-500 - wall.centre.x) + wall.normal.y * (500 - wall.centre.y)
                XCTAssertGreaterThan(towardHoleCentre, 0, "a hole wall faces into the hole, \(winding) hole")
            }
        }
    }

    /// The batch culls front faces, and the front is counter-clockwise in NDC with +y up. Seen by a real
    /// camera outside the volume, the near wall must therefore be the front (culled) and the far wall the
    /// back (drawn): far walls only. This ties the winding to the projection the renderer uses.
    func testNearWallIsFrontFacingOnScreenAndFarWallIsNot() throws {
        let surface = makeSurface()
        let result = build([volume("box", .b, rings: [box(-2_000, -2_000, 2_000, 2_000)], floor: .msl(ft: 2_000),
                                   ceiling: .msl(ft: 6_000), on: surface)], on: surface)
        let walls = triangles(of: try XCTUnwrap(result.volumes.first), in: result.mesh).filter { !$0.isFlat }
        // East of the box at its mid height, looking west.
        let eye = F3Vec3(x: 12_000, y: 0, z: 4_000 * Self.feet)
        let matrix = Flight3DProjection.perspective(fovYDeg: 60, aspect: 1.5, nearM: 10, farM: 100_000)
            * Flight3DProjection.view(eye: eye, yawDeg: 270, pitchDownDeg: 0)
        func isCounterClockwiseOnScreen(_ t: Triangle) -> Bool {
            let ndc = t.corners.map { corner -> F3Point2 in
                let clip = matrix.transform(corner.p)
                return F3Point2(x: clip.x / clip.w, y: clip.y / clip.w)
            }
            return (ndc[1].x - ndc[0].x) * (ndc[2].y - ndc[0].y) - (ndc[1].y - ndc[0].y) * (ndc[2].x - ndc[0].x) > 0
        }
        let near = walls.filter { $0.centre.x > 1_999 }, far = walls.filter { $0.centre.x < -1_999 }
        XCTAssertEqual(near.count, 2)
        XCTAssertEqual(far.count, 2)
        XCTAssertTrue(near.allSatisfy(isCounterClockwiseOnScreen), "the near wall shows its front and is culled")
        XCTAssertTrue(far.allSatisfy { !isCounterClockwiseOnScreen($0) }, "the far wall shows its back and is drawn")
    }

    func testCapTrianglesInBothWindings() throws {
        let surface = makeSurface()
        // An L: a concave footprint, so the caps are a real triangulation and not one fan.
        let shape = [pt(0, 0), pt(8_000, 0), pt(8_000, 3_000), pt(3_000, 3_000), pt(3_000, 7_000), pt(0, 7_000)]
        let hole = box(500, 500, 2_000, 2_000)
        let cases: [(name: String, rings: [[F3Point2]], areaM2: Double)] = [
            ("an L", [shape], areaM2(shape)),
            ("an L with a hole", [shape, hole], areaM2(shape) - areaM2(hole)),
        ]
        let floorM = 2_000 * Self.feet, ceilingM = 6_000 * Self.feet
        for item in cases {
            let result = build([volume("l", .d, rings: item.rings, floor: .msl(ft: 2_000), ceiling: .msl(ft: 6_000), on: surface)],
                               on: surface)
            XCTAssertEqual(result.capsFailed, 0, item.name)
            let drawn = try XCTUnwrap(result.volumes.first)
            let flat = zip(triples(of: drawn, in: result.mesh), triangles(of: drawn, in: result.mesh)).filter { $0.1.isFlat }
            for (heightM, alpha, what) in [(floorM, Flight3DLimits.floorCapAlpha, "floor cap"),
                                           (ceilingM, Flight3DLimits.ceilingCapAlpha, "ceiling cap")] {
                let cap = flat.filter { abs($0.1.a.p.z - heightM) < 0.01 }
                XCTAssertFalse(cap.isEmpty, "\(what) of \(item.name)")
                XCTAssertTrue(cap.allSatisfy { pair in pair.1.corners.allSatisfy { $0.color.a == alpha } }, "\(what) alpha")
                let up = cap.filter { $0.1.areaFromAboveM2 > 0 }, down = cap.filter { $0.1.areaFromAboveM2 < 0 }
                XCTAssertEqual(up.count, down.count, "\(what) of \(item.name): as many triangles wound one way as the other")
                XCTAssertEqual(up.count + down.count, cap.count, "no cap triangle without area")
                // Each triangle wound one way has exactly one twin on the same three vertices wound the other.
                XCTAssertEqual(up.map { Set($0.0) }.sorted { $0.sorted().lexicographicallyPrecedes($1.sorted()) },
                               down.map { Set($0.0) }.sorted { $0.sorted().lexicographicallyPrecedes($1.sorted()) },
                               "\(what) of \(item.name)")
                XCTAssertEqual(Set(up.map { Set($0.0) }).count, up.count, "\(what): no triangle is written more than twice")
                // And one winding alone covers the footprint exactly: the hole is not filled in.
                let covered = up.reduce(0) { $0 + $1.1.areaFromAboveM2 }
                XCTAssertEqual(covered, item.areaM2, accuracy: item.areaM2 * 1e-4, "\(what) of \(item.name)")
            }
            XCTAssertEqual(flat.count, flat.filter { abs($0.1.a.p.z - floorM) < 0.01 || abs($0.1.a.p.z - ceilingM) < 0.01 }.count,
                           "caps lie at the floor and at the ceiling and nowhere else")
        }
    }

    func testOutlineOnlyClassesHaveNoFill() throws {
        let surface = makeSurface()
        let ring = box(1_000, 1_000, 6_000, 6_000)
        for cls in Flight3DAirspaceClass.allCases {
            let result = build([volume("area", cls, rings: [ring], floor: .msl(ft: 2_000), ceiling: .msl(ft: 8_000), on: surface)],
                               on: surface)
            let drawn = try XCTUnwrap(result.volumes.first)
            let outlineOnly = cls == .w || cls == .a || cls == .moa
            XCTAssertEqual(cls.isOutlineOnly, outlineOnly)
            if outlineOnly {
                XCTAssertEqual(drawn.indexCount, 0, "\(cls.rawValue) has no fill")
                XCTAssertEqual(result.mesh, .empty, "\(cls.rawValue) writes nothing to the mesh")
            } else {
                // Four walls, and two caps of two triangles each in both windings.
                XCTAssertEqual(drawn.indexCount, 3 * (8 + 8), "\(cls.rawValue) is filled")
            }
            XCTAssertEqual(rims(of: 0, in: result).count, 2, "\(cls.rawValue) has its rims either way")
            XCTAssertEqual(drawn.label, "AREA 100/SFC")
            XCTAssertEqual(drawn.cls, cls)
        }
    }

    func testSafetyGroupWallsAreDenserAndEveryThemeUsesItsOwnTable() throws {
        let surface = makeSurface()
        let ring = box(1_000, 1_000, 6_000, 6_000)
        for theme in [Flight3DTheme.day, .cockpit, .night] {
            let palette = Flight3DPalette.make(theme)
            for cls in Flight3DAirspaceClass.allCases where !cls.isOutlineOnly {
                let result = build([volume("area", cls, rings: [ring], floor: .msl(ft: 2_000), ceiling: .msl(ft: 8_000), on: surface)],
                                   on: surface, palette: palette)
                let all = triangles(of: try XCTUnwrap(result.volumes.first), in: result.mesh)
                let want = palette.airspace(cls)
                let wallAlpha = cls.isSafetyGroup ? Flight3DLimits.wallAlphaSafety : Flight3DLimits.wallAlpha
                XCTAssertEqual(cls.isSafetyGroup, cls == .tfr || cls == .p || cls == .r)
                for corner in all.flatMap(\.corners) {
                    XCTAssertEqual([corner.color.r, corner.color.g, corner.color.b], [want.r, want.g, want.b],
                                   "\(cls.rawValue) in the \(theme.rawValue) theme")
                    XCTAssertEqual(corner.aux, 0, "aux is the terrain's field")
                    if theme == .night { XCTAssertTrue(Flight3DPalette.passesNightRule(corner.color), cls.rawValue) }
                }
                XCTAssertTrue(all.filter { !$0.isFlat }.flatMap(\.corners).allSatisfy { $0.color.a == wallAlpha },
                              "\(cls.rawValue) wall alpha")
            }
        }
        XCTAssertGreaterThan(Flight3DLimits.wallAlphaSafety, Flight3DLimits.wallAlpha)
    }

    func testUpcomingIsFainterAndLabelled() throws {
        let surface = makeSurface()
        let ring = box(-3_000, 4_000, 3_000, 9_000)
        func tfr(upcoming: Bool) -> Flight3DAirspaceResult {
            build([volume("tfr 4/1234", .tfr, rings: [ring], floor: .msl(ft: 1_000), ceiling: .msl(ft: 5_000),
                          upcoming: upcoming, on: surface)], on: surface)
        }
        let active = tfr(upcoming: false), upcoming = tfr(upcoming: true)
        let now = try XCTUnwrap(active.volumes.first), later = try XCTUnwrap(upcoming.volumes.first)
        XCTAssertEqual(now.label, "TFR 4/1234 100/SFC")
        XCTAssertEqual(later.label, "UPCOMING TFR 4/1234 100/SFC")
        XCTAssertFalse(now.isUpcoming)
        XCTAssertTrue(later.isUpcoming, "the engine dashes its rims from this flag")

        XCTAssertEqual(active.mesh.indices, upcoming.mesh.indices, "the same shape")
        XCTAssertEqual(active.rimPoints, upcoming.rimPoints)
        XCTAssertEqual(active.mesh.vertexCount, upcoming.mesh.vertexCount)
        var alphas: Set<Float> = []
        for n in 0 ..< active.mesh.vertexCount {
            let solid = vertex(active.mesh, n), faint = vertex(upcoming.mesh, n)
            XCTAssertEqual(solid.p, faint.p)
            XCTAssertEqual([solid.color.r, solid.color.g, solid.color.b], [faint.color.r, faint.color.g, faint.color.b])
            XCTAssertEqual(faint.color.a, solid.color.a * Flight3DLimits.upcomingAlphaScale, accuracy: 1e-7,
                           "every vertex of an upcoming volume is fainter by the same factor")
            alphas.insert(solid.color.a)
        }
        XCTAssertEqual(alphas, [Flight3DLimits.wallAlphaSafety, Flight3DLimits.floorCapAlpha, Flight3DLimits.ceilingCapAlpha])
        XCTAssertLessThan(Flight3DLimits.upcomingAlphaScale, 1)
    }

    func testBowTieKeepsItsWallsAndIsCountedAsACapFailure() throws {
        let surface = makeSurface()
        // Two of its edges cross, so no set of triangles has the area the ring claims.
        let bowTie = [pt(0, 0), pt(2_000, 2_000), pt(2_000, 0), pt(0, 1_000)]
        XCTAssertGreaterThan(areaM2(bowTie), Flight3DLimits.minRingAreaM2)
        let sound = box(5_000, 5_000, 8_000, 8_000)
        let result = build([volume("bow tie", .r, rings: [bowTie], floor: .msl(ft: 2_000), ceiling: .msl(ft: 6_000), on: surface),
                            volume("sound", .r, rings: [sound], floor: .msl(ft: 2_000), ceiling: .msl(ft: 6_000), on: surface),
                            // No cap is wanted here, so none can fail.
                            volume("bow tie without caps", .r, rings: [bowTie], floor: .surface, ceiling: .unlimited, on: surface)],
                           on: surface)
        XCTAssertEqual(result.volumes.count, 3, "a ring that cannot be filled is still drawn")
        XCTAssertEqual(result.capsFailed, 1)
        let twisted = try XCTUnwrap(result.volumes.first { $0.id == "bow tie" })
        let walls = triangles(of: twisted, in: result.mesh)
        XCTAssertEqual(walls.count, 8, "four walls")
        XCTAssertTrue(walls.allSatisfy { !$0.isFlat }, "and no cap on a guess")
        XCTAssertFalse(twisted.limits.questionable, "its limits are not in doubt")
        XCTAssertEqual(rims(of: try XCTUnwrap(result.volumes.firstIndex { $0.id == "bow tie" }), in: result).count, 2)
        let whole = try XCTUnwrap(result.volumes.first { $0.id == "sound" })
        XCTAssertEqual(triangles(of: whole, in: result.mesh).filter(\.isFlat).count, 8)
    }

    // MARK: Rims and labels

    func testEveryVolumeHasARim() throws {
        // Rough ground, so that "on the surface" is a different height at every ring point.
        let surface = makeSurface { row, col in 300 + 40 * Double((row * 7 + col * 13) % 11) }
        let ring = box(-9_000, -7_000, -1_000, 2_000), other = box(3_000, 1_000, 11_000, 8_000)
        let hole = box(5_000, 3_000, 7_000, 5_000)
        let offBlock = box(40_000, 0, 46_000, 6_000)
        let offered = [
            volume("surface to unlimited", .b, rings: [ring], floor: .surface, ceiling: .unlimited, on: surface),
            volume("surface to ceiling", .d, rings: [ring], floor: .surface, ceiling: .msl(ft: 4_000), on: surface),
            volume("shelf", .c, rings: [other], floor: .msl(ft: 3_000), ceiling: .msl(ft: 8_000), on: surface),
            volume("floor and open top", .r, rings: [other], floor: .msl(ft: 3_000), ceiling: .unlimited, on: surface),
            volume("outline only", .moa, rings: [ring], floor: .agl(ft: 500), ceiling: .msl(ft: 17_999), on: surface),
            volume("outline only, open", .w, rings: [ring], floor: .surface, ceiling: .unlimited, on: surface),
            volume("fallback", .tfr, rings: [other], floor: .missing, ceiling: .surface, on: surface),
            volume("above the scene", .r, rings: [ring], floor: .msl(ft: 24_000), ceiling: .msl(ft: 50_000), on: surface),
            volume("with a hole", .p, rings: [other, hole], floor: .surface, ceiling: .msl(ft: 6_000), on: surface),
            volume("off the terrain", .a, rings: [offBlock], floor: .surface, ceiling: .unlimited, on: surface),
        ]
        let result = build(offered, on: surface)
        XCTAssertEqual(result.volumes.count, offered.count)

        // The rims tile `rimPoints` in order, volume by volume.
        var next = 0
        for (k, rim) in result.rims.enumerated() {
            XCTAssertEqual(rim.start, next, "rim \(k) begins where the one before ended")
            XCTAssertGreaterThanOrEqual(rim.count, 3, "a rim is a closed ring")
            XCTAssertTrue(result.volumes.indices.contains(rim.volume))
            if k > 0 { XCTAssertGreaterThanOrEqual(rim.volume, result.rims[k - 1].volume) }
            next += rim.count
        }
        XCTAssertEqual(next, result.rimPoints.count)

        for (index, drawn) in result.volumes.enumerated() {
            let outline = rims(of: index, in: result)
            let ringCount = drawn.id == "with a hole" ? 2 : 1
            XCTAssertFalse(outline.isEmpty, "\(drawn.id) has a rim")
            XCTAssertEqual(outline.count, ringCount * (drawn.limits.openTop ? 1 : 2),
                           "\(drawn.id): a lower rim round every ring, and a top rim when the top is not open")
            XCTAssertTrue(outline.allSatisfy { $0.count == 4 }, "\(drawn.id): one point for each ring vertex")
            // In each pair the top rim comes first; the last rim of a ring is always the lower one.
            for (k, rim) in outline.enumerated() {
                let isTop = !drawn.limits.openTop && k % 2 == 0
                for point in rim {
                    let groundM = surface.heightM(x: point.x, y: point.y) ?? surface.lowestM
                    if isTop {
                        XCTAssertEqual(point.z, drawn.limits.ceilingM, "\(drawn.id): a top rim is at the ceiling")
                    } else if drawn.limits.hasFloorCap {
                        XCTAssertEqual(point.z, max(drawn.limits.floorM, groundM + Flight3DLimits.rimLiftMinM), accuracy: 1e-6,
                                       "\(drawn.id): a floor rim is at the floor where the floor is above the ground")
                    } else {
                        XCTAssertEqual(point.z, groundM + Flight3DLimits.rimLiftMinM, accuracy: 1e-6,
                                       "\(drawn.id): a ground rim stands on the drawn surface at its own point")
                    }
                    if !isTop {
                        XCTAssertGreaterThanOrEqual(point.z, groundM + Flight3DLimits.rimLiftMinM - 1e-6,
                                                    "\(drawn.id): no lower rim point is under the ground")
                    }
                }
            }
        }
        let away = try XCTUnwrap(result.volumes.firstIndex { $0.id == "off the terrain" })
        XCTAssertTrue(rims(of: away, in: result)[0].allSatisfy { $0.z == surface.lowestM + Flight3DLimits.rimLiftMinM },
                      "where the surface has no height a ground rim takes the scene's lowest")
        let rough = try XCTUnwrap(result.volumes.firstIndex { $0.id == "surface to unlimited" })
        XCTAssertGreaterThan(Set(rims(of: rough, in: result)[0].map(\.z)).count, 1, "the ground rim follows the ground")
    }

    /// A floor stated above ground is drawn from the LOWEST ground under the footprint. On a slope that
    /// level is inside the hill for most of the ring, and with an open top the volume would have no rim to
    /// be seen by. Measured on the bundled table near Fallon before this rule: a restricted area and a MOA
    /// with not one rim point above the surface.
    func testLowerRimRidesOnTheSurfaceWhereTheFloorIsUnderIt() throws {
        let surface = makeSurface { _, col in 200 + 50 * Double(col) }
        let ring = cellBox(surface, rows: 8 ... 30, cols: 6 ... 33)
        let result = build([volume("low moa", .moa, rings: [ring], floor: .agl(ft: 100), ceiling: .msl(ft: 18_000), on: surface)],
                           on: surface)
        let drawn = try XCTUnwrap(result.volumes.first)
        XCTAssertTrue(drawn.limits.openTop, "FL180 is the scene top: no top rim")
        XCTAssertEqual(drawn.limits.floorM, 500 + 100 * Self.feet, accuracy: 1e-6, "100 ft over the lowest cell")
        let outline = rims(of: 0, in: result)
        XCTAssertEqual(outline.count, 1)
        var onTheGround = 0, atTheFloor = 0
        for point in outline[0] {
            let groundM = try XCTUnwrap(surface.heightM(x: point.x, y: point.y))
            XCTAssertGreaterThanOrEqual(point.z, groundM + Flight3DLimits.rimLiftMinM - 1e-6, "never under the drawn ground")
            XCTAssertGreaterThanOrEqual(point.z, drawn.limits.floorM, "never under the floor")
            if point.z > drawn.limits.floorM { onTheGround += 1 } else { atTheFloor += 1 }
        }
        XCTAssertEqual(onTheGround, 2, "the two east corners, where the ground is 1,300 m above the floor")
        XCTAssertEqual(atTheFloor, 2, "the two west corners, where the floor clears the ground")
        XCTAssertGreaterThanOrEqual(drawn.labelAnchor.z,
                                    try XCTUnwrap(surface.heightM(x: drawn.labelAnchor.x, y: drawn.labelAnchor.y)),
                                    "the label is anchored on the rim that is drawn")

        // A floor that clears the ground everywhere is untouched.
        let level = makeSurface { _, _ in 100 }
        let shelf = build([volume("shelf", .b, rings: [ring], floor: .msl(ft: 3_000), ceiling: .unlimited, on: level)], on: level)
        XCTAssertTrue(rims(of: 0, in: shelf)[0].allSatisfy { $0.z == 3_000 * Self.feet })
    }

    func testLabelTextAndAnchor() throws {
        let surface = makeSurface { _, _ in 400 }
        // The corner nearest the scene origin is (2,000, 1,000).
        let ring = box(2_000, 1_000, 9_000, 6_000)
        func one(_ name: String, _ limitsText: String, floor: Flight3DLimit, ceiling: Flight3DLimit, upcoming: Bool = false) throws -> Flight3DVolume {
            var input = volume("as-17", .tfr, rings: [ring], floor: floor, ceiling: ceiling, upcoming: upcoming, on: surface)
            input.name = name
            input.limitsText = limitsText
            return try XCTUnwrap(build([input], on: surface).volumes.first)
        }
        let capped = try one("LOS ANGELES CLASS B", "100/50", floor: .msl(ft: 5_000), ceiling: .msl(ft: 10_000))
        XCTAssertEqual(capped.id, "as-17")
        XCTAssertEqual(capped.label, "LOS ANGELES CLASS B 100/50")
        XCTAssertEqual(capped.labelAnchor.x, 2_000, accuracy: 1e-3)
        XCTAssertEqual(capped.labelAnchor.y, 1_000, accuracy: 1e-3)
        XCTAssertEqual(capped.labelAnchor.z, 10_000 * Self.feet, accuracy: 1e-6, "at the top rim")
        XCTAssertEqual(capped.centroid.x, 5_500, accuracy: 1e-3)
        XCTAssertEqual(capped.centroid.y, 3_500, accuracy: 1e-3)
        XCTAssertEqual(capped.centroid.z, 7_500 * Self.feet, accuracy: 1e-6)

        let open = try one("R-2508", "UNL/50", floor: .msl(ft: 5_000), ceiling: .unlimited)
        XCTAssertEqual(open.label, "R-2508 UNL/50")
        XCTAssertEqual(open.labelAnchor.z, 5_000 * Self.feet, accuracy: 1e-6, "an open top has no top rim: the floor rim")

        let doubtful = try one("TFR 4/1234", "--/SFC", floor: .surface, ceiling: .missing, upcoming: true)
        XCTAssertEqual(doubtful.label, "UPCOMING TFR 4/1234 --/SFC ?")
        XCTAssertEqual(doubtful.labelAnchor.z, 400 + Flight3DLimits.rimLiftMinM, accuracy: 1e-6, "no floor either: the ground rim")

        // An L whose vertex average is not its centroid.
        let shape = [pt(0, 0), pt(8_000, 0), pt(8_000, 2_000), pt(2_000, 2_000), pt(2_000, 8_000), pt(0, 8_000)]
        let concave = try XCTUnwrap(build([volume("l", rings: [shape], on: surface)], on: surface).volumes.first)
        // Two rectangles: 8,000 x 2,000 about (4,000, 1,000) and 2,000 x 6,000 about (1,000, 5,000).
        XCTAssertEqual(concave.centroid.x, (16 * 4_000 + 12 * 1_000) / 28.0, accuracy: 0.01)
        XCTAssertEqual(concave.centroid.y, (16 * 1_000 + 12 * 5_000) / 28.0, accuracy: 0.01)
    }

    // MARK: Rings

    func testRingsWithoutAShapeAreSkippedAndCounted() throws {
        let surface = makeSurface()
        let sound = box(1_000, 1_000, 6_000, 6_000)
        let sliver = box(0, 0, 150, 150)                                   // 22,500 m2: under minRingAreaM2
        XCTAssertLessThan(areaM2(sliver), Flight3DLimits.minRingAreaM2)
        let tooMany = circle(x: 0, y: 0, radiusM: 8_000, count: Flight3DLimits.maxRingVertices + 1)
        let atTheCap = circle(x: 0, y: 0, radiusM: 8_000, count: Flight3DLimits.maxRingVertices)
        var noRings = volume("no rings", rings: [], on: surface)
        noRings.rings = []
        let closed = sound + [sound[0]]                                    // the table repeats the first point
        let result = build([
            volume("sound", rings: [sound], on: surface),
            volume("sliver", rings: [sliver], on: surface),
            volume("too many points", rings: [tooMany], on: surface),
            volume("two points", rings: [[pt(0, 0), pt(5_000, 5_000)]], on: surface),
            volume("a line", rings: [[pt(0, 0), pt(5_000, 5_000), pt(10_000, 10_000)]], on: surface),
            noRings,
            volume("at the point cap", rings: [atTheCap], on: surface),
            volume("sliver of a hole", rings: [sound, sliver], on: surface),
            volume("closed ring", rings: [closed], on: surface),
        ], on: surface)
        XCTAssertEqual(result.requested, 9)
        XCTAssertEqual(Set(result.volumes.map(\.id)), ["sound", "at the point cap", "sliver of a hole", "closed ring"])
        XCTAssertEqual(result.ringsSkipped, 6, "five volumes without an outer ring, and one hole")
        XCTAssertEqual(result.capsFailed, 0)

        let holed = try XCTUnwrap(result.volumes.firstIndex { $0.id == "sliver of a hole" })
        XCTAssertEqual(rims(of: holed, in: result).count, 2, "the hole that was skipped has no rim and no wall")
        XCTAssertEqual(result.volumes[holed].indexCount, 3 * (8 + 4), "four walls and a ceiling cap")
        let repeated = try XCTUnwrap(result.volumes.firstIndex { $0.id == "closed ring" })
        XCTAssertEqual(rims(of: repeated, in: result)[0].count, 4, "the closing duplicate is not a fifth corner")
        let round = try XCTUnwrap(result.volumes.firstIndex { $0.id == "at the point cap" })
        XCTAssertEqual(rims(of: round, in: result)[0].count, Flight3DLimits.maxRingVertices)
    }

    func testHoleIsWalledOutlinedAndCutFromTheCaps() throws {
        let surface = makeSurface()
        let outer = box(-6_000, -6_000, 6_000, 6_000), hole = box(-2_000, -1_000, 1_000, 2_000)
        let result = build([volume("ring", .b, rings: [outer, hole], floor: .msl(ft: 2_000), ceiling: .msl(ft: 6_000), on: surface)],
                           on: surface)
        XCTAssertEqual(result.capsFailed, 0)
        let drawn = try XCTUnwrap(result.volumes.first)
        XCTAssertEqual(rims(of: 0, in: result).count, 4, "top and floor rim round the outer ring and round the hole")
        let all = triangles(of: drawn, in: result.mesh)
        XCTAssertEqual(all.filter { !$0.isFlat }.count, 16)
        let ceiling = all.filter { $0.isFlat && abs($0.a.p.z - 6_000 * Self.feet) < 0.01 && $0.areaFromAboveM2 > 0 }
        XCTAssertEqual(ceiling.reduce(0) { $0 + $1.areaFromAboveM2 }, areaM2(outer) - areaM2(hole), accuracy: 2_000,
                       "the cap is the outer ring less the hole")
        for cap in ceiling {
            let inHole = cap.centre.x > -2_000 && cap.centre.x < 1_000 && cap.centre.y > -1_000 && cap.centre.y < 2_000
            XCTAssertFalse(inHole, "no cap triangle lies over the hole")
        }
    }

    // MARK: Caps and order

    func testCapsDropLowestSafetyFarthestFirstAndCount() throws {
        let surface = makeSurface()
        let classes = Flight3DAirspaceClass.allCases

        // More volumes than maxVolumes: squares at growing distances, every class in turn.
        let count = Flight3DLimits.maxVolumes + 4
        let squares = (0 ..< count).map { k in box(2_000 + 250 * Double(k), 300, 3_000 + 250 * Double(k), 1_300) }
        let squareClasses = (0 ..< count).map { classes[$0 % classes.count] }
        let offered = (0 ..< count).map { volume("v\($0)", squareClasses[$0], rings: [squares[$0]], on: surface) }
        let result = build(offered, on: surface)
        let order = keepOrder(squares, squareClasses)
        XCTAssertEqual(result.requested, count, "every volume offered is counted")
        XCTAssertEqual(result.volumes.count, Flight3DLimits.maxVolumes)
        XCTAssertEqual(result.volumes.map(\.id), order.prefix(Flight3DLimits.maxVolumes).map { "v\($0)" },
                       "kept in order: most restrictive class first, then nearest first")
        let dropped = order.suffix(4)
        XCTAssertTrue(dropped.allSatisfy { squareClasses[$0] == .d }, "what is dropped is of the least restrictive class")
        let keptD = order.prefix(Flight3DLimits.maxVolumes).filter { squareClasses[$0] == .d }
        XCTAssertLessThan(try XCTUnwrap(keptD.map { nearestM(squares[$0]) }.max()),
                          try XCTUnwrap(dropped.map { nearestM(squares[$0]) }.min()), "and the farthest of that class")
        XCTAssertEqual(result.volumes.first?.cls, .tfr)
        XCTAssertEqual(result.rims.map(\.volume).max(), Flight3DLimits.maxVolumes - 1)

        // The rim cap. Each circle is one ground rim of 200 points: thirty fill maxRimPoints exactly.
        XCTAssertEqual(Flight3DLimits.maxRimPoints, 30 * 200)
        let circles = (0 ..< 40).map { k in circle(x: -24_000 + 1_200 * Double(k), y: 9_000, radiusM: 3_000, count: 200) }
        let circleClasses = (0 ..< 40).map { classes[$0 % classes.count] }
        let round = (0 ..< 40).map { volume("c\($0)", circleClasses[$0], rings: [circles[$0]], floor: .surface, ceiling: .unlimited, on: surface) }
        let capped = build(round, on: surface)
        let roundOrder = keepOrder(circles, circleClasses)
        XCTAssertEqual(capped.requested, 40)
        XCTAssertEqual(capped.volumes.map(\.id), roundOrder.prefix(30).map { "c\($0)" })
        XCTAssertEqual(capped.rimPoints.count, Flight3DLimits.maxRimPoints, "filled to the cap and not past it")
        XCTAssertLessThanOrEqual(capped.mesh.vertexCount, Flight3DLimits.maxAirspaceVertices)
        XCTAssertLessThanOrEqual(capped.mesh.indices.count, Flight3DLimits.maxAirspaceIndices)
        let lastKept = try XCTUnwrap(roundOrder.prefix(30).last), firstDropped = roundOrder[30]
        XCTAssertLessThanOrEqual(circleClasses[lastKept].safetyRank, circleClasses[firstDropped].safetyRank)

        // Nothing is kept behind a volume that did not fit: a small square that WOULD fit is still left out
        // when a more restrictive area before it was. What is missing is never more important than what shows.
        let big = (0 ..< 29).map { k in circle(x: -24_000 + 1_500 * Double(k), y: -9_000, radiusM: 3_000, count: 200) }
        var mixed = (0 ..< 29).map { volume("c\($0)", .b, rings: [big[$0]], floor: .surface, ceiling: .unlimited, on: surface) }
        mixed.append(volume("too big", .c, rings: [circle(x: 0, y: 20_000, radiusM: 3_000, count: 250)], floor: .surface,
                            ceiling: .unlimited, on: surface))
        mixed.append(volume("small and last", .d, rings: [box(0, 30_000, 1_000, 31_000)], floor: .surface, ceiling: .unlimited,
                            on: surface))
        let stopped = build(mixed, on: surface)
        XCTAssertEqual(stopped.requested, 31)
        XCTAssertEqual(stopped.volumes.count, 29)
        XCTAssertEqual(stopped.rimPoints.count, 29 * 200)
        XCTAssertFalse(stopped.volumes.contains { $0.id == "too big" || $0.id == "small and last" })

        // Why only the rim cap is driven here. A volume has at least one rim point for each ring point, and
        // for each ring point at most four wall vertices and six wall indices, and (holes bridged in) at most
        // 5/3 vertices and ten indices of each cap. The most fill for a rim point is an open top over a floor
        // cap: under six vertices and sixteen indices. So the rim cap is always met before the mesh caps. If
        // the constants change so that this stops being true, the mesh caps can bind and need their own test.
        XCTAssertLessThanOrEqual(6 * Flight3DLimits.maxRimPoints, Flight3DLimits.maxAirspaceVertices)
        XCTAssertLessThanOrEqual(16 * Flight3DLimits.maxRimPoints, Flight3DLimits.maxAirspaceIndices)
    }

    func testVolumesComeBackMostRestrictiveThenNearestFirst() throws {
        let surface = makeSurface()
        // Offered in 2D-map order reversed (D first), each class at two distances, the far one first.
        let ranked: [Flight3DAirspaceClass] = [.tfr, .p, .r, .b, .c, .w, .moa, .a, .d]
        var offered: [Flight3DVolumeInput] = []
        for cls in ranked.reversed() {
            offered.append(volume("\(cls.rawValue) far", cls, rings: [box(9_000, 0, 12_000, 3_000)], on: surface))
            offered.append(volume("\(cls.rawValue) near", cls, rings: [box(1_000, 0, 4_000, 3_000)], on: surface))
        }
        let result = build(offered, on: surface)
        XCTAssertEqual(result.volumes.map(\.id), ranked.flatMap { ["\($0.rawValue) near", "\($0.rawValue) far"] })
        XCTAssertEqual(ranked.map(\.safetyRank), Array(0 ..< 9))

        // Each volume's fill is one run of the index array, in the same order, over its own vertices.
        var nextIndex = 0, nextVertex = 0
        for drawn in result.volumes {
            XCTAssertEqual(drawn.indexStart, nextIndex, drawn.id)
            let used = triples(of: drawn, in: result.mesh).flatMap { $0 }
            if let low = used.min(), let high = used.max() {
                XCTAssertEqual(low, nextVertex, "\(drawn.id) starts at the vertex after the volume before it")
                nextVertex = high + 1
            }
            nextIndex += drawn.indexCount
        }
        XCTAssertEqual(nextIndex, result.mesh.indices.count)
        XCTAssertEqual(nextVertex, result.mesh.vertexCount)
        XCTAssertTrue(result.mesh.vertices.allSatisfy(\.isFinite))

        let again = build(offered, on: surface)
        XCTAssertEqual(again.mesh, result.mesh, "the same request builds the same mesh")
        XCTAssertEqual(again.volumes, result.volumes)
        XCTAssertEqual(again.rimPoints, result.rimPoints)
        XCTAssertEqual(again.rims, result.rims)

        let none = build([], on: surface)
        XCTAssertEqual(none.mesh, .empty)
        XCTAssertEqual([none.volumes.count, none.rims.count, none.rimPoints.count, none.requested, none.capsFailed, none.ringsSkipped],
                       [0, 0, 0, 0, 0, 0])
    }

    private func placed(_ id: String, _ cls: Flight3DAirspaceClass, x: Double, y: Double, z: Double = 1_000) -> Flight3DVolume {
        let limits = Flight3DResolvedLimits(floorM: 0, ceilingM: 2 * z, hasFloorCap: false, hasCeilingCap: true,
                                            openTop: false, questionable: false)
        return Flight3DVolume(id: id, cls: cls, label: id, isUpcoming: false, indexStart: 0, indexCount: 0,
                              centroid: F3Vec3(x: x, y: y, z: z), labelAnchor: F3Vec3(x: x, y: y, z: 2 * z), limits: limits)
    }

    func testDrawOrderSafetyGroupLastFarToNear() {
        let volumes = [
            placed("d 10", .d, x: 10_000, y: 0), placed("tfr 30", .tfr, x: 0, y: 30_000), placed("b 20", .b, x: -20_000, y: 0),
            placed("r 5", .r, x: 3_000, y: 4_000), placed("moa 40", .moa, x: 0, y: -40_000), placed("p 30", .p, x: 30_000, y: 0),
            placed("c 20", .c, x: 0, y: 20_000, z: 9_000),
        ]
        var order = [99, 98, 97]                                           // what was there is replaced
        order.reserveCapacity(Flight3DLimits.maxVolumes)
        let capacity = order.capacity
        Flight3DAirspaceBuilder.drawOrder(volumes, eye: F3Vec3(x: 0, y: 0, z: 2_000), into: &order)
        XCTAssertEqual(order.map { volumes[$0].id }, ["moa 40", "b 20", "c 20", "d 10", "tfr 30", "p 30", "r 5"],
                       "other classes far to near, then the safety group far to near; equal distances keep their order")
        XCTAssertEqual(order.capacity, capacity, "no allocation once the array has its capacity")

        // Height plays no part: the distance is horizontal.
        var fromAbove: [Int] = []
        Flight3DAirspaceBuilder.drawOrder(volumes, eye: F3Vec3(x: 0, y: 0, z: 30_000), into: &fromAbove)
        XCTAssertEqual(fromAbove, order)

        // The order follows the eye.
        var moved: [Int] = []
        Flight3DAirspaceBuilder.drawOrder(volumes, eye: F3Vec3(x: 0, y: -39_000, z: 2_000), into: &moved)
        XCTAssertEqual(moved.map { volumes[$0].id }, ["c 20", "b 20", "d 10", "moa 40", "tfr 30", "p 30", "r 5"])

        // A full house, against a plain stable sort.
        var dice = Dice(state: 96)
        let classes = Flight3DAirspaceClass.allCases
        let many = (0 ..< Flight3DLimits.maxVolumes).map { k in
            placed("v\(k)", classes[k % classes.count], x: Double(Int.random(in: -40 ... 40, using: &dice)) * 1_000,
                   y: Double(Int.random(in: -40 ... 40, using: &dice)) * 1_000)
        }
        let eye = F3Vec3(x: 1_500, y: -2_500, z: 3_000)
        func distanceM2(_ v: Flight3DVolume) -> Double {
            (v.centroid.x - eye.x) * (v.centroid.x - eye.x) + (v.centroid.y - eye.y) * (v.centroid.y - eye.y)
        }
        let want = many.indices.sorted { a, b in
            let groupA = many[a].cls.isSafetyGroup ? 1 : 0, groupB = many[b].cls.isSafetyGroup ? 1 : 0
            if groupA != groupB { return groupA < groupB }
            if distanceM2(many[a]) != distanceM2(many[b]) { return distanceM2(many[a]) > distanceM2(many[b]) }
            return a < b
        }
        Flight3DAirspaceBuilder.drawOrder(many, eye: eye, into: &order)
        XCTAssertEqual(order, want)
        XCTAssertEqual(order.capacity, capacity)
        XCTAssertEqual(order.sorted(), Array(many.indices), "every volume is listed once")

        Flight3DAirspaceBuilder.drawOrder([], eye: eye, into: &order)
        XCTAssertEqual(order, [])
    }

    // MARK: Real data

    /// The bundled airspace table over the bundled terrain, as the bridge offers it around three busy
    /// airports. The offered counts are facts about today's `airspace.json`; when a data cycle moves them,
    /// update the pins with the measured values in the same commit as the data.
    func testRealScenesWithinCaps() throws {
        let places: [(name: String, centre: F3Coord, offered: Int)] = [
            ("KLAX", Flight3DTestSupport.klax, 51), ("KJFK", Flight3DTestSupport.kjfk, 39), ("KDCA", Self.kdca, 48),
        ]
        for place in places {
            let plan = Flight3DTestSupport.plan(centre: place.centre)
            let surface = Flight3DTerrainBuilder.surface(window: try Flight3DTestSupport.terrainWindow(plan: plan), plan: plan)
            let offered = try Flight3DTestSupport.airspace(near: place.centre, radiusNm: Flight3DLimits.airspaceRadiusNm)
            XCTAssertEqual(offered.count, place.offered, "volumes offered within 40 NM of \(place.name)")
            let result = build(offered, on: surface)

            XCTAssertEqual(result.requested, offered.count, place.name)
            XCTAssertEqual(result.volumes.count, result.requested, "every volume offered at \(place.name) is kept")
            XCTAssertEqual(Set(result.volumes.map(\.id)), Set(offered.map(\.id)), place.name)
            XCTAssertEqual(result.capsFailed, 0, "every cap at \(place.name) is filled through the area gate")
            XCTAssertEqual(result.ringsSkipped, 0, place.name)

            // Measured: 3,200 to 4,700 vertices, 7,700 to 12,500 indices, 1,240 to 1,810 rim points.
            XCTAssertLessThan(result.mesh.vertexCount, Flight3DLimits.maxAirspaceVertices / 8, place.name)
            XCTAssertLessThan(result.mesh.indices.count, Flight3DLimits.maxAirspaceIndices / 8, place.name)
            XCTAssertGreaterThan(result.rimPoints.count, 1_000, place.name)
            XCTAssertLessThan(result.rimPoints.count, Flight3DLimits.maxRimPoints / 3, "the rims leave the ribbon budget room at \(place.name)")
            XCTAssertTrue(result.mesh.vertices.allSatisfy(\.isFinite), place.name)
            XCTAssertTrue(result.mesh.indices.allSatisfy { Int($0) < result.mesh.vertexCount }, place.name)
            XCTAssertEqual(result.volumes.reduce(0) { $0 + $1.indexCount }, result.mesh.indices.count, place.name)

            let inputs = Dictionary(uniqueKeysWithValues: offered.map { ($0.id, $0) })
            for (index, drawn) in result.volumes.enumerated() {
                let input = try XCTUnwrap(inputs[drawn.id])
                let what = "\(drawn.label) at \(place.name)"
                XCTAssertEqual(drawn.indexCount > 0, !drawn.cls.isOutlineOnly && drawn.limits.floorM < drawn.limits.ceilingM, what)
                XCTAssertLessThanOrEqual(drawn.limits.ceilingM, Self.topM, what)
                XCTAssertLessThanOrEqual(drawn.limits.floorM, drawn.limits.ceilingM, what)
                // The table states every reference and the grid covers these scenes, so the only doubt left
                // is a limit the table does not give. A volume that merely begins above the scene is not one.
                XCTAssertEqual(drawn.limits.questionable, input.floor == .missing || input.ceiling == .missing, what)
                XCTAssertEqual(drawn.label.hasSuffix(" ?"), drawn.limits.questionable, what)

                let outline = rims(of: index, in: result)
                XCTAssertFalse(outline.isEmpty, "a rim for \(what)")
                let lower = try XCTUnwrap(outline.last)
                for point in lower {
                    if let groundM = surface.heightM(x: point.x, y: point.y) {
                        XCTAssertGreaterThanOrEqual(point.z, groundM + Flight3DLimits.rimLiftMinM - 1e-6,
                                                    "the lower rim is not under the ground: \(what)")
                    }
                }
            }
            if place.name == "KDCA" {
                // R-4008 is FL250 to FL850 and one part of R-4006 FL200 to FL250: both wholly above this scene.
                let high = result.volumes.filter { $0.limits.floorM == Self.topM }
                XCTAssertEqual(high.map(\.label).sorted(), ["R-4006 FL250/FL200", "R-4008 FL850/FL250"])
                XCTAssertTrue(high.allSatisfy { $0.indexCount == 0 && !$0.limits.questionable })
                XCTAssertEqual(result.volumes.filter(\.limits.questionable).map(\.label), ["R-4006 --/SFC ?"])
            }
        }
    }

    // MARK: Release-only: the guards behind the asserts

    #if !DEBUG
    /// In a debug build each of these inputs stops at its assert. In a release build the guard beside it must
    /// give the documented fallback and never trap.
    func testReleaseFallbacksNeverTrap() throws {
        let terrain = (lowestM: 300.0, highestM: 900.0)
        let topM = Self.topM
        let fallback = Flight3DResolvedLimits(floorM: -50, ceilingM: topM, hasFloorCap: false, hasCeilingCap: false,
                                              openTop: true, questionable: true)
        // A figure that is not a number, or beyond any published limit, is read as a limit that is missing.
        for ft in [Double.nan, .infinity, -.infinity, 250_000, -250_000] {
            for floor in [Flight3DLimit.msl(ft: ft), .agl(ft: ft)] {
                let surfaceInDoubt = Flight3DResolvedLimits(floorM: -50, ceilingM: 3_048, hasFloorCap: false, hasCeilingCap: true,
                                                            openTop: false, questionable: true)
                assertLimits(resolve(floor, .msl(ft: 10_000), terrain: terrain), surfaceInDoubt, "floor \(floor)")
                assertLimits(resolve(floor, .msl(ft: 10_000), terrain: nil), surfaceInDoubt, "no terrain, floor \(floor)")
            }
            for ceiling in [Flight3DLimit.msl(ft: ft), .agl(ft: ft), .unknownReference(ft: ft)] {
                let openInDoubt = Flight3DResolvedLimits(floorM: 609.6, ceilingM: topM, hasFloorCap: true, hasCeilingCap: false,
                                                         openTop: true, questionable: true)
                assertLimits(resolve(.msl(ft: 2_000), ceiling, terrain: terrain), openInDoubt, "ceiling \(ceiling)")
            }
        }
        // Extremes that are not two heights in order are no terrain at all.
        for bad in [(lowestM: 900.0, highestM: 300.0), (lowestM: Double.nan, highestM: 300.0), (lowestM: 0.0, highestM: Double.infinity)] {
            assertLimits(resolve(.agl(ft: 500), .msl(ft: 10_000), terrain: bad), fallback, "terrain \(bad)")
        }
        // A scene that is not a box is replaced by one of the least scene height.
        let upsideDown = Flight3DAirspaceBuilder.resolve(floor: .surface, ceiling: .unlimited, terrain: nil,
                                                         sceneFloorM: 6_000, sceneTopM: 5_000)
        XCTAssertEqual(upsideDown.floorM, 6_000)
        XCTAssertEqual(upsideDown.ceilingM, 6_000 + topM, accuracy: 1e-6)
        let noScene = Flight3DAirspaceBuilder.resolve(floor: .surface, ceiling: .msl(ft: 5_000), terrain: nil,
                                                      sceneFloorM: .nan, sceneTopM: .nan)
        assertLimits(noScene, Flight3DResolvedLimits(floorM: 0, ceilingM: 1_524, hasFloorCap: false, hasCeilingCap: true,
                                                     openTop: false, questionable: false), "no scene box")

        // A ring with a point that is not a number is not drawn, and is counted.
        let surface = makeSurface()
        var broken = volume("broken", rings: [box(0, 0, 3_000, 3_000)], on: surface)
        broken.rings[0][1] = F3Coord(latDeg: .nan, lonDeg: -115)
        var holed = volume("bad hole", rings: [box(0, 0, 6_000, 6_000), box(1_000, 1_000, 2_000, 2_000)], on: surface)
        holed.rings[1][0] = F3Coord(latDeg: 40, lonDeg: .infinity)
        let result = build([broken, holed], on: surface)
        XCTAssertEqual(result.requested, 2)
        XCTAssertEqual(result.volumes.map(\.id), ["bad hole"])
        XCTAssertEqual(result.ringsSkipped, 2)
        XCTAssertEqual(rims(of: 0, in: result).count, 2, "the outer ring's two rims and none for the hole")
        XCTAssertTrue(result.mesh.vertices.allSatisfy(\.isFinite))

        // Neither a surface without a lowest height nor a scene top that is not a number reaches a vertex.
        let lost = Flight3DTerrainSurface(frame: surface.frame, cellRows: surface.cellRows, cellCols: surface.cellCols,
                                          westX: surface.westX, northY: surface.northY, cellEastM: surface.cellEastM,
                                          cellNorthM: surface.cellNorthM, cornerM: surface.cornerM, rawM: surface.rawM,
                                          lowestM: .nan, highestM: .nan, hasAnyData: true, hasMissingData: false)
        let sound = volume("sound", rings: [box(0, 0, 3_000, 3_000)], floor: .missing, ceiling: .missing, on: surface)
        let onLost = Flight3DAirspaceBuilder.build(volumes: [sound], surface: lost, sceneTopM: .nan, palette: day)
        let drawn = try XCTUnwrap(onLost.volumes.first)
        XCTAssertEqual(drawn.limits.floorM, -Flight3DLimits.surfaceFloorBelowLowestM)
        XCTAssertEqual(drawn.limits.ceilingM, topM - Flight3DLimits.surfaceFloorBelowLowestM, accuracy: 1e-6)
        XCTAssertGreaterThan(drawn.indexCount, 0)
        XCTAssertTrue(onLost.mesh.vertices.allSatisfy(\.isFinite))
        XCTAssertTrue(onLost.rimPoints.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })

        // More volumes than the cap: the extra ones are left out. An eye that is not a number is the origin.
        let many = (0 ..< Flight3DLimits.maxVolumes + 5).map { placed("v\($0)", .b, x: Double($0) * 100, y: 0) }
        var order: [Int] = []
        Flight3DAirspaceBuilder.drawOrder(many, eye: F3Vec3(x: .nan, y: .infinity, z: 0), into: &order)
        XCTAssertEqual(order, Array((0 ..< Flight3DLimits.maxVolumes).reversed()))
    }
    #endif
}
