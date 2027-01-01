import XCTest
@testable import ATCTranscribe

/// The terrain of the 3D view: where the block of cells goes, how high the drawn ground is, and when its
/// cells are coloured against the aircraft's altitude.
///
/// The elevation grid is a safety artifact (every cell holds the highest ground inside it), and a picture
/// drawn from it must not undo that. So the tests here are mostly about three promises that cannot be seen to
/// be broken by looking at a frame:
///
/// 1. The drawn surface is never below the cell it covers, on the real grid, at every point tried.
/// 2. `heightM` answers for the very triangles the mesh draws: same corners, same diagonal.
/// 3. A cell without data is not drawn and has no height, and the colouring is off, with a reason, whenever
///    the altitude it would be measured against cannot be vouched for.
///
/// Real-data tests read the bundled grid through `Flight3DTestSupport` and skip when it is not on this
/// machine; the synthetic ones run everywhere. Random points are seeded, so a failure repeats.
final class Flight3DTerrainTests: XCTestCase {

    // MARK: Fixtures

    private struct Dice: RandomNumberGenerator {                         // SplitMix64
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func pick(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &self) }
    }

    private struct Vertex {
        let x: Double, y: Double, z: Double
        let color: Flight3DColor
        let aux: Float
    }

    private static let grid = Flight3DTestSupport.bundledGrid
    private static let grandCanyon = F3Coord(latDeg: 36.10, lonDeg: -112.10)
    private static let florida = F3Coord(latDeg: 27.80, lonDeg: -81.50)
    private static let northEdge = F3Coord(latDeg: 49.90, lonDeg: -110.00)
    private let day = Flight3DPalette.make(.day)

    private func makePlan(_ centre: F3Coord, cellsPerDegree: Double = Flight3DTerrainTests.grid.cellsPerDegree) -> Flight3DTerrainPlan {
        Flight3DTerrainPlan.make(centre: centre, latMaxDeg: Self.grid.latMaxDeg, lonMinDeg: Self.grid.lonMinDeg,
                                 cellsPerDegree: cellsPerDegree)
    }

    /// A block of 2 x `half` cells a side on the bundled grid's lattice, anchored at 40 N, 115 W: small enough
    /// that a test can name its cells one by one.
    private func smallPlan(half: Int) -> Flight3DTerrainPlan {
        let cornerRow = 600, cornerCol = 600
        return Flight3DTerrainPlan(
            anchor: F3Coord(latDeg: Self.grid.latMaxDeg - Double(cornerRow) / Self.grid.cellsPerDegree,
                            lonDeg: Self.grid.lonMinDeg + Double(cornerCol) / Self.grid.cellsPerDegree),
            cornerRow: cornerRow, cornerCol: cornerCol, halfRows: half, halfCols: half,
            readRowStart: cornerRow - half - 1, readColStart: cornerCol - half - 1,
            readRows: 2 * half + 2, readCols: 2 * half + 2)
    }

    /// A surface whose cells are given by LOCAL row and column: (0, 0) is the block's north-west cell, and
    /// the apron is row or column -1 and one past the last.
    private func makeSurface(_ plan: Flight3DTerrainPlan, grid: Flight3DTestSupport.GridHeader = Flight3DTerrainTests.grid,
                         local height: (_ row: Int, _ col: Int) -> Double?) -> Flight3DTerrainSurface {
        let firstRow = plan.cornerRow - plan.halfRows, firstCol = plan.cornerCol - plan.halfCols
        let window = Flight3DTestSupport.syntheticWindow(plan: plan, grid: grid) { row, col in
            height(row - firstRow, col - firstCol)
        }
        return Flight3DTerrainBuilder.surface(window: window, plan: plan)
    }

    /// Made-up relief in steps of 100 m up to 2,400 m: steep, with equal neighbours here and there, so both
    /// diagonals and the tie all occur many times in one block.
    private func roughM(_ row: Int, _ col: Int) -> Double {
        var dice = Dice(state: UInt64(truncatingIfNeeded: row &* 73_856_093 ^ col &* 19_349_663))
        return Double(dice.next() % 25) * 100
    }

    private func vertex(_ mesh: Flight3DMesh, _ n: Int) -> Vertex {
        let at = n * Flight3DLimits.vertexFloats
        let v = mesh.vertices
        return Vertex(x: Double(v[at]), y: Double(v[at + 1]), z: Double(v[at + 2]),
                      color: Flight3DColor(r: v[at + 3], g: v[at + 4], b: v[at + 5], a: v[at + 6]), aux: v[at + 7])
    }

    private func cornerM(_ surface: Flight3DTerrainSurface, _ i: Int, _ j: Int) -> Float {
        surface.cornerM[i * (surface.cellCols + 1) + j]
    }

    private func rawM(_ surface: Flight3DTerrainSurface, _ row: Int, _ col: Int) -> Float {
        surface.rawM[row * surface.cellCols + col]
    }

    private func centre(_ surface: Flight3DTerrainSurface, _ row: Int, _ col: Int) -> F3Point2 {
        F3Point2(x: surface.westX + (Double(col) + 0.5) * surface.cellEastM,
                 y: surface.northY - (Double(row) + 0.5) * surface.cellNorthM)
    }

    /// A rectangle that covers cells `rows` x `cols` and no other, counter-clockwise. It is drawn a metre
    /// inside their outer edges, so that each of its vertices lies in one of those cells and not on a line
    /// shared with a neighbour.
    private func ring(_ surface: Flight3DTerrainSurface, rows: ClosedRange<Int>, cols: ClosedRange<Int>) -> [F3Point2] {
        let west = surface.westX + Double(cols.lowerBound) * surface.cellEastM + 1
        let east = surface.westX + Double(cols.upperBound + 1) * surface.cellEastM - 1
        let north = surface.northY - Double(rows.lowerBound) * surface.cellNorthM - 1
        let south = surface.northY - Double(rows.upperBound + 1) * surface.cellNorthM + 1
        return [F3Point2(x: west, y: south), F3Point2(x: east, y: south), F3Point2(x: east, y: north), F3Point2(x: west, y: north)]
    }

    /// For every cell, its place among the drawn cells in mesh order (row-major), or nil when it is not drawn.
    private func ordinals(_ surface: Flight3DTerrainSurface) -> [Int?] {
        var next = 0
        return surface.rawM.map { value in
            guard value.isFinite else { return nil }
            next += 1
            return next - 1
        }
    }

    private func randomPoint(in surface: Flight3DTerrainSurface, _ dice: inout Dice) -> F3Point2 {
        F3Point2(x: dice.pick(surface.westX ... surface.westX + Double(surface.cellCols) * surface.cellEastM),
                 y: dice.pick(surface.northY - Double(surface.cellRows) * surface.cellNorthM ... surface.northY))
    }

    // MARK: Plan

    func testPlanSizesAt24_40_50NStayUnderCaps() {
        let expected: [(latDeg: Double, halfCols: Int)] = [(24, 66), (40, 79), (50, 94)]
        for (latDeg, halfCols) in expected {
            let plan = makePlan(F3Coord(latDeg: latDeg, lonDeg: -100))
            let cellEastM = Flight3DGeo.metersPerDegreeLat * cos(latDeg * .pi / 180) / 60
            let wanted = Int((Flight3DLimits.terrainHalfExtentNm * 1_852 / cellEastM).rounded(.up))
            XCTAssertEqual(plan.halfRows, Flight3DLimits.terrainHalfRows)
            XCTAssertEqual(plan.halfCols, halfCols, "columns needed to reach 60 NM east and west at \(latDeg) N")
            XCTAssertEqual(plan.halfCols, min(Flight3DLimits.terrainMaxHalfCols, wanted))
            XCTAssertGreaterThanOrEqual(Double(plan.halfCols) * cellEastM, Flight3DLimits.fadeRingEndNm * 1_852,
                                        "the block reaches past the ring where terrain has faded to sky")

            let cells = 4 * plan.halfRows * plan.halfCols
            XCTAssertLessThanOrEqual(cells, Flight3DLimits.maxTerrainCells)
            XCTAssertLessThanOrEqual(4 * cells, Flight3DLimits.maxTerrainVertices)
            XCTAssertLessThanOrEqual(6 * cells, Flight3DLimits.maxTerrainIndices)

            XCTAssertEqual(plan.readRowStart, plan.cornerRow - plan.halfRows - 1, "one cell of apron to the north")
            XCTAssertEqual(plan.readColStart, plan.cornerCol - plan.halfCols - 1, "and to the west")
            XCTAssertEqual(plan.readRows, 2 * plan.halfRows + 2)
            XCTAssertEqual(plan.readCols, 2 * plan.halfCols + 2)
        }
        let widest = makePlan(F3Coord(latDeg: 50, lonDeg: -100))
        XCTAssertEqual(4 * widest.halfRows * widest.halfCols, 22_560, "120 x 188 cells at the grid's north edge")

        let finer = makePlan(F3Coord(latDeg: 50, lonDeg: -100), cellsPerDegree: 120)
        XCTAssertEqual(finer.halfCols, Flight3DLimits.terrainMaxHalfCols, "a finer grid stops at the column cap")
        XCTAssertEqual(4 * finer.halfRows * finer.halfCols, Flight3DLimits.maxTerrainCells)
    }

    func testAnchorIsALatticeCorner() {
        let cpd = Self.grid.cellsPerDegree
        let centres = [Flight3DTestSupport.rainier, Flight3DTestSupport.klax, F3Coord(latDeg: 40, lonDeg: -100),
                       F3Coord(latDeg: 24.004, lonDeg: -124.996), F3Coord(latDeg: 61.3, lonDeg: -149.9)]
        for centre in centres {
            let plan = makePlan(centre)
            XCTAssertEqual(plan.anchor.latDeg, Self.grid.latMaxDeg - Double(plan.cornerRow) / cpd, accuracy: 1e-12)
            XCTAssertEqual(plan.anchor.lonDeg, Self.grid.lonMinDeg + Double(plan.cornerCol) / cpd, accuracy: 1e-12)
            XCTAssertLessThanOrEqual(abs(plan.anchor.latDeg - centre.latDeg) * cpd, 0.5 + 1e-9, "the NEAREST corner")
            XCTAssertLessThanOrEqual(abs(plan.anchor.lonDeg - centre.lonDeg) * cpd, 0.5 + 1e-9)

            let surface = makeSurface(plan) { _, _ in 0 }
            XCTAssertEqual(surface.frame.anchor, plan.anchor, "the world origin is the anchor")
            XCTAssertEqual(surface.cellRows, 2 * plan.halfRows)
            XCTAssertEqual(surface.cellCols, 2 * plan.halfCols)
            XCTAssertEqual(surface.cellNorthM, Flight3DGeo.metersPerDegreeLat / cpd, accuracy: 1e-9)
            XCTAssertEqual(surface.cellEastM, surface.cellNorthM * cos(plan.anchor.latDeg * .pi / 180), accuracy: 1e-9)
            XCTAssertEqual(surface.westX, -Double(plan.halfCols) * surface.cellEastM, accuracy: 1e-9)
            XCTAssertEqual(surface.northY, Double(plan.halfRows) * surface.cellNorthM, accuracy: 1e-9)

            // The data lattice is an exact rectangular grid in the local frame: that is why the query is exact.
            for (down, right) in [(0, 0), (-plan.halfRows, -plan.halfCols), (plan.halfRows, plan.halfCols), (17, -23)] {
                let corner = F3Coord(latDeg: Self.grid.latMaxDeg - Double(plan.cornerRow + down) / cpd,
                                     lonDeg: Self.grid.lonMinDeg + Double(plan.cornerCol + right) / cpd)
                let world = surface.frame.world(corner, altitudeM: 0)
                XCTAssertEqual(world.x, surface.westX + Double(plan.halfCols + right) * surface.cellEastM, accuracy: 1e-5)
                XCTAssertEqual(world.y, surface.northY - Double(plan.halfRows + down) * surface.cellNorthM, accuracy: 1e-5)
            }
        }

        let corner = F3Coord(latDeg: 40, lonDeg: -100)
        let cell = 1 / cpd
        let near = makePlan(F3Coord(latDeg: corner.latDeg + 0.4 * cell, lonDeg: corner.lonDeg + 0.4 * cell))
        XCTAssertEqual(near.cornerRow, 600)
        XCTAssertEqual(near.cornerCol, 1_500)
        let next = makePlan(F3Coord(latDeg: corner.latDeg + 0.6 * cell, lonDeg: corner.lonDeg + 0.6 * cell))
        XCTAssertEqual(next.cornerRow, 599, "past the middle of a cell the anchor is the next corner north")
        XCTAssertEqual(next.cornerCol, 1_501, "and east")
    }

    func testWindowCellsAreGlobalAndNilOutside() {
        let window = Flight3DTerrainWindow(rowStart: 10, colStart: -2, rows: 2, cols: 3, latMaxDeg: 50, lonMinDeg: -125,
                                           cellsPerDegree: 60, heightsM: [1, 2, 3, 4, Flight3DTerrainWindow.noData, -6])
        XCTAssertEqual(window.cellM(row: 10, col: -2), 1, "indices are the grid's, not the window's")
        XCTAssertEqual(window.cellM(row: 10, col: 0), 3)
        XCTAssertEqual(window.cellM(row: 11, col: -2), 4)
        XCTAssertEqual(window.cellM(row: 11, col: 0), -6, "ground below sea level is a height, not a gap")
        XCTAssertNil(window.cellM(row: 11, col: -1), "the no-data value is not a height")
        XCTAssertNil(window.cellM(row: 9, col: -2))
        XCTAssertNil(window.cellM(row: 12, col: -2))
        XCTAssertNil(window.cellM(row: 10, col: -3))
        XCTAssertNil(window.cellM(row: 10, col: 1))
        XCTAssertNil(window.cellM(row: 0, col: 0), "a window-relative index is not accepted")
    }

    // MARK: Surface

    func testCornerMaxOnSyntheticGrid() {
        let plan = smallPlan(half: 3)
        // Flat 100 m with one spike, one high cell in the apron, and no data in the south-west.
        let height: (Int, Int) -> Double? = { row, col in
            if row == 2 && col == 3 { return 900 }
            if row == -1 && col == 0 { return 700 }
            if row >= 4 && col <= 1 { return nil }
            return 100
        }
        let surface = makeSurface(plan, local: height)
        XCTAssertEqual(surface.cornerM.count, 49)
        XCTAssertEqual(surface.rawM.count, 36)

        for (i, j) in [(2, 3), (2, 4), (3, 3), (3, 4)] {
            XCTAssertEqual(cornerM(surface, i, j), 900, "every corner of the spike cell is raised to it")
        }
        XCTAssertEqual(cornerM(surface, 1, 3), 100, "a corner that does not touch the spike is not")
        XCTAssertEqual(cornerM(surface, 0, 0), 700, "the apron supplies the cells outside the block")
        XCTAssertEqual(cornerM(surface, 0, 1), 700)
        XCTAssertEqual(cornerM(surface, 0, 2), 100)
        XCTAssertEqual(rawM(surface, 0, 0), 100, "the apron cell itself is not one of the block's cells")
        XCTAssertEqual(rawM(surface, 2, 3), 900)
        XCTAssertTrue(rawM(surface, 4, 0).isNaN)
        for (i, j) in [(5, 0), (5, 1), (6, 0), (6, 1)] {
            XCTAssertTrue(cornerM(surface, i, j).isNaN, "a corner touched by no cell with data has no height")
        }
        XCTAssertEqual(cornerM(surface, 4, 0), 100, "one cell with data is enough")
        XCTAssertEqual(cornerM(surface, 6, 2), 100)

        XCTAssertEqual(surface.lowestM, 100)
        XCTAssertEqual(surface.highestM, 900)
        XCTAssertTrue(surface.hasAnyData)
        XCTAssertTrue(surface.hasMissingData)
        let spike = centre(surface, 2, 3), flat = centre(surface, 0, 4), gap = centre(surface, 5, 0)
        XCTAssertEqual(surface.heightM(x: spike.x, y: spike.y), 900)
        XCTAssertEqual(surface.heightM(x: flat.x, y: flat.y), 100)
        XCTAssertNil(surface.heightM(x: gap.x, y: gap.y))
        XCTAssertEqual(surface.heightM(x: surface.westX, y: surface.northY), 700, "the surface passes through its corners")

        assertCornersAreMaximaOfTouchingCells(plan: smallPlan(half: 8))
    }

    /// The rule itself, against an independent count on rough ground with gaps.
    private func assertCornersAreMaximaOfTouchingCells(plan roughPlan: Flight3DTerrainPlan) {
        let firstRow = roughPlan.cornerRow - roughPlan.halfRows, firstCol = roughPlan.cornerCol - roughPlan.halfCols
        let window = Flight3DTestSupport.syntheticWindow(plan: roughPlan) { row, col in
            (row + 2 * col) % 7 == 0 ? nil : self.roughM(row, col)
        }
        let rough = Flight3DTerrainBuilder.surface(window: window, plan: roughPlan)
        for i in 0 ... rough.cellRows {
            for j in 0 ... rough.cellCols {
                let touching = [(i - 1, j - 1), (i - 1, j), (i, j - 1), (i, j)].compactMap {
                    window.cellM(row: firstRow + $0.0, col: firstCol + $0.1)
                }
                let corner = cornerM(rough, i, j)
                if let highest = touching.max() {
                    XCTAssertEqual(Double(corner), highest, "corner (\(i), \(j))")
                } else {
                    XCTAssertTrue(corner.isNaN, "corner (\(i), \(j))")
                }
            }
        }
        for row in 0 ..< rough.cellRows {
            for col in 0 ..< rough.cellCols {
                let cell = window.cellM(row: firstRow + row, col: firstCol + col)
                XCTAssertEqual(rawM(rough, row, col).isFinite ? Double(rawM(rough, row, col)) : nil, cell)
            }
        }
    }

    func testSurfaceNeverBelowRawCellOnRealGrid() throws {
        let places: [(name: String, centre: F3Coord)] = [
            ("Rainier", Flight3DTestSupport.rainier), ("Aspen", Flight3DTestSupport.aspen), ("Grand Canyon", Self.grandCanyon),
            ("KSFO", Flight3DTestSupport.ksfo), ("Florida", Self.florida), ("49.9 N edge", Self.northEdge),
        ]
        var dice = Dice(state: 0x5EED_0001)
        for place in places {
            let plan = Flight3DTestSupport.plan(centre: place.centre)
            let surface = Flight3DTerrainBuilder.surface(window: try Flight3DTestSupport.terrainWindow(plan: plan), plan: plan)
            XCTAssertTrue(surface.hasAnyData, place.name)

            // The premise of the proof, for every cell: no corner is below a cell it belongs to.
            for row in 0 ..< surface.cellRows {
                for col in 0 ..< surface.cellCols where rawM(surface, row, col).isFinite {
                    let raw = rawM(surface, row, col)
                    let lowestCorner = min(min(cornerM(surface, row, col), cornerM(surface, row, col + 1)),
                                           min(cornerM(surface, row + 1, col), cornerM(surface, row + 1, col + 1)))
                    XCTAssertGreaterThanOrEqual(lowestCorner, raw, "\(place.name) cell (\(row), \(col))")
                }
            }
            // And its conclusion, at 2,000 points.
            var compared = 0
            for _ in 0 ..< 2_000 {
                let p = randomPoint(in: surface, &dice)
                guard let raw = surface.rawCellM(x: p.x, y: p.y) else {
                    XCTAssertNil(surface.heightM(x: p.x, y: p.y), "\(place.name): no surface where there is no data")
                    continue
                }
                guard let height = surface.heightM(x: p.x, y: p.y) else {
                    XCTFail("\(place.name): a cell with data has no drawn height at \(p)")
                    continue
                }
                XCTAssertGreaterThanOrEqual(height, raw, "\(place.name): the drawn ground is below its cell at \(p)")
                XCTAssertLessThanOrEqual(height, surface.highestM)
                compared += 1
            }
            if place.name == "49.9 N edge" {
                XCTAssertTrue(surface.hasMissingData, "the block reaches past the grid's north edge at 50 N")
                XCTAssertTrue(compared > 1_000 && compared < 2_000, "part of the block has data and part has none: \(compared)")
            } else {
                XCTAssertFalse(surface.hasMissingData, place.name)
                XCTAssertEqual(compared, 2_000, place.name)
            }
        }
    }

    /// On a cell's diagonal the two sloping terms of the triangle cancel, and in floating point they cancel to
    /// a hair under the corner height as often as over it. The surface keeps its answer inside the triangle's
    /// corner range, so "never below the cell" holds exactly and not to within rounding: a terrain comparison
    /// made with `>=` must not flicker along a line.
    func testRoundingNeverPutsSurfaceBelowCell() {
        let plan = makePlan(F3Coord(latDeg: 40, lonDeg: -115))
        // 317 m spikes on a sparse lattice in 100 m ground. The cell south-west of each spike has corners
        // 100, 317, 100, 100: its level diagonal runs NW-SE, with a slope on one side of it.
        let surface = makeSurface(plan) { row, col in row % 4 == 1 && col % 4 == 2 ? 317 : 100 }
        var onDiagonal = 0, sloping = 0
        for row in stride(from: 2, to: surface.cellRows, by: 4) {
            for col in stride(from: 1, to: surface.cellCols, by: 4) {
                XCTAssertEqual(cornerM(surface, row, col + 1), 317)
                XCTAssertTrue(surface.splitsNWSE(row: row, col: col))
                for step in 1 ..< 40 {
                    let t = Double(step) / 40
                    let x = surface.westX + (Double(col) + t) * surface.cellEastM
                    let y = surface.northY - (Double(row) + t) * surface.cellNorthM
                    guard let height = surface.heightM(x: x, y: y) else { return XCTFail("cell (\(row), \(col)) has data") }
                    XCTAssertGreaterThanOrEqual(height, 100, "cell (\(row), \(col)) at \(t) along its diagonal")
                    XCTAssertEqual(height, 100, accuracy: 1e-6)
                    onDiagonal += 1
                }
                let above = surface.heightM(x: surface.westX + (Double(col) + 0.75) * surface.cellEastM,
                                            y: surface.northY - (Double(row) + 0.25) * surface.cellNorthM)
                if let above, abs(above - 208.5) < 1e-6 { sloping += 1 }
            }
        }
        XCTAssertGreaterThan(onDiagonal, 40_000)
        XCTAssertEqual(sloping * 39, onDiagonal, "beside the diagonal the same cells do slope: half way up to the 317 m corner")
    }

    /// The surface must address the grid exactly as the app's lookup does: north up, west left, floor binning.
    /// A transposed or mirrored block would still pass every self-consistency test above.
    func testRawCellIsTheContainingCellOfTheGridOnRealGrid() throws {
        let plan = Flight3DTestSupport.plan(centre: Flight3DTestSupport.rainier)
        let surface = Flight3DTerrainBuilder.surface(window: try Flight3DTestSupport.terrainWindow(plan: plan), plan: plan)
        var dice = Dice(state: 0x5EED_0002)
        for _ in 0 ..< 60 {
            let p = randomPoint(in: surface, &dice)
            let coord = surface.frame.coord(x: p.x, y: p.y)
            XCTAssertEqual(surface.rawCellM(x: p.x, y: p.y), try Flight3DTestSupport.bundledCellM(at: coord), "at \(coord)")
        }
        let summit = surface.frame.world(Flight3DTestSupport.rainier, altitudeM: 0)
        let summitCellM = try XCTUnwrap(surface.rawCellM(x: summit.x, y: summit.y))
        XCTAssertEqual(summitCellM, 4_392, accuracy: 80, "Mount Rainier is 4,392 m; its cell holds the highest ground in it")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(surface.heightM(x: summit.x, y: summit.y)), summitCellM)
        XCTAssertEqual(surface.highestM, summitCellM, "and nothing within 60 NM is higher")
    }

    func testHeightEqualsMeshTrianglesExactly() throws {
        let plan = Flight3DTestSupport.plan(centre: Flight3DTestSupport.klax)
        let rough = makeSurface(plan) { row, col in (row * 31 + col) % 97 == 0 ? nil : self.roughM(row, col) }
        var dice = Dice(state: 0x5EED_0003)
        assertHeightMatchesMesh(rough, points: 5_000, dice: &dice, "rough synthetic ground")

        let rainier = Flight3DTestSupport.plan(centre: Flight3DTestSupport.rainier)
        let real = Flight3DTerrainBuilder.surface(window: try Flight3DTestSupport.terrainWindow(plan: rainier), plan: rainier)
        assertHeightMatchesMesh(real, points: 5_000, dice: &dice, "Rainier")
    }

    /// For random points: the mesh triangle over the point, evaluated barycentrically, against `heightM`.
    ///
    /// Two comparisons. With the triangle's corners at their exact lattice positions the two must agree to a
    /// micrometre: same corners, same diagonal, same plane. With the corners where the mesh really has them
    /// (narrowed to Float, steps of up to 8 mm 100 km from the anchor) the planes differ by that step times
    /// the triangle's slope, so the tolerance is 1 mm plus exactly that.
    private func assertHeightMatchesMesh(_ surface: Flight3DTerrainSurface, points: Int, dice: inout Dice, _ name: String,
                                         file: StaticString = #filePath, line: UInt = #line) {
        let mesh = Flight3DTerrainBuilder.mesh(surface, palette: day)
        let ordinal = ordinals(surface)
        let floatStepM = Double(Float(max(abs(surface.westX), abs(surface.northY))).ulp)
        var compared = 0, nwse = 0, nesw = 0
        for _ in 0 ..< points {
            let p = randomPoint(in: surface, &dice)
            let col = min(Int((p.x - surface.westX) / surface.cellEastM), surface.cellCols - 1)
            let row = min(Int((surface.northY - p.y) / surface.cellNorthM), surface.cellRows - 1)
            guard let cell = ordinal[row * surface.cellCols + col] else {
                XCTAssertNil(surface.heightM(x: p.x, y: p.y), "\(name): a cell that is not drawn has no height", file: file, line: line)
                continue
            }
            guard let height = surface.heightM(x: p.x, y: p.y) else {
                XCTFail("\(name): a drawn cell has no height at \(p)", file: file, line: line)
                continue
            }
            let lattice = [(row, col), (row, col + 1), (row + 1, col), (row + 1, col + 1)].map {
                F3Point2(x: surface.westX + Double($0.1) * surface.cellEastM, y: surface.northY - Double($0.0) * surface.cellNorthM)
            }
            var best: (exact: Double, drawn: Double, slope: Double, inside: Double)?
            for triangle in 0 ..< 2 {
                let n = (0 ..< 3).map { Int(mesh.indices[6 * cell + 3 * triangle + $0]) }
                let v = n.map { vertex(mesh, $0) }
                let exactW = barycentric(p, lattice[n[0] - 4 * cell], lattice[n[1] - 4 * cell], lattice[n[2] - 4 * cell])
                let drawnW = barycentric(p, F3Point2(x: v[0].x, y: v[0].y), F3Point2(x: v[1].x, y: v[1].y), F3Point2(x: v[2].x, y: v[2].y))
                let inside = min(exactW.0, exactW.1, exactW.2)
                if best == nil || inside > (best?.inside ?? 0) {
                    let relief = max(v[0].z, v[1].z, v[2].z) - min(v[0].z, v[1].z, v[2].z)
                    best = (exactW.0 * v[0].z + exactW.1 * v[1].z + exactW.2 * v[2].z,
                            drawnW.0 * v[0].z + drawnW.1 * v[1].z + drawnW.2 * v[2].z,
                            relief * (1 / surface.cellEastM + 1 / surface.cellNorthM), inside)
                }
            }
            guard let found = best else { continue }
            XCTAssertGreaterThanOrEqual(found.inside, -1e-9, "\(name): the cell's two triangles cover it", file: file, line: line)
            XCTAssertEqual(height, found.exact, accuracy: 1e-6, "\(name): query and mesh triangle differ at \(p)", file: file, line: line)
            XCTAssertEqual(height, found.drawn, accuracy: 1e-3 + floatStepM * found.slope,
                           "\(name): query and drawn triangle differ at \(p)", file: file, line: line)
            compared += 1
            if surface.splitsNWSE(row: row, col: col) { nwse += 1 } else { nesw += 1 }
        }
        XCTAssertGreaterThan(compared, points * 9 / 10, "\(name)", file: file, line: line)
        XCTAssertTrue(nwse > points / 10 && nesw > points / 10, "\(name): both diagonals were exercised (\(nwse), \(nesw))", file: file, line: line)
    }

    /// Weights of `p` in triangle a, b, c (they sum to 1; all are >= 0 inside).
    private func barycentric(_ p: F3Point2, _ a: F3Point2, _ b: F3Point2, _ c: F3Point2) -> (Double, Double, Double) {
        let det = (b.y - c.y) * (a.x - c.x) + (c.x - b.x) * (a.y - c.y)
        let wa = ((b.y - c.y) * (p.x - c.x) + (c.x - b.x) * (p.y - c.y)) / det
        let wb = ((c.y - a.y) * (p.x - c.x) + (a.x - c.x) * (p.y - c.y)) / det
        return (wa, wb, 1 - wa - wb)
    }

    func testDiagonalRuleAndTie() {
        // One 1,000 m cell in flat ground at 0: each diagonal neighbour has exactly one raised corner.
        let surface = makeSurface(smallPlan(half: 3)) { row, col in row == 3 && col == 3 ? 1_000 : 0 }
        XCTAssertFalse(surface.splitsNWSE(row: 2, col: 2), "SE corner raised: NE and SW differ least, so the split is NE-SW")
        XCTAssertFalse(surface.splitsNWSE(row: 4, col: 4), "NW corner raised: the same")
        XCTAssertTrue(surface.splitsNWSE(row: 2, col: 4), "SW corner raised: NW and SE differ least")
        XCTAssertTrue(surface.splitsNWSE(row: 4, col: 2), "NE corner raised: the same")
        XCTAssertTrue(surface.splitsNWSE(row: 0, col: 0), "flat ground is a tie, and a tie takes NW-SE")
        XCTAssertTrue(surface.splitsNWSE(row: 3, col: 3), "so is the flat top of the raised cell")
        XCTAssertTrue(surface.splitsNWSE(row: 2, col: 3), "and an even slope: both diagonals climb 1,000 m")

        // The split runs along the level diagonal, so the middle of each diagonal neighbour stays down. The
        // other diagonal would put a 500 m ridge through it.
        for (row, col) in [(2, 2), (2, 4), (4, 2), (4, 4)] {
            let middle = centre(surface, row, col)
            XCTAssertEqual(surface.heightM(x: middle.x, y: middle.y), 0, "cell (\(row), \(col))")
        }
        let west = surface.westX + 2 * surface.cellEastM, north = surface.northY - 2 * surface.cellNorthM
        let towardSpike = surface.heightM(x: west + 0.75 * surface.cellEastM, y: north - 0.75 * surface.cellNorthM)
        XCTAssertEqual(try XCTUnwrap(towardSpike), 500, accuracy: 1e-9, "in the NE-SW cell the far triangle climbs to the raised corner")
        let slope = surface.heightM(x: surface.westX + 3.5 * surface.cellEastM, y: surface.northY - 2.25 * surface.cellNorthM)
        XCTAssertEqual(try XCTUnwrap(slope), 250, accuracy: 1e-9, "a quarter of the way down the even slope")

        // The mesh uses the same rule: (NW, SW, SE), (NW, SE, NE) or (NW, SW, NE), (NE, SW, SE).
        let mesh = Flight3DTerrainBuilder.mesh(surface, palette: day)
        let ordinal = ordinals(surface)
        for (row, col, order) in [(0, 0, [0, 2, 3, 0, 3, 1]), (2, 4, [0, 2, 3, 0, 3, 1]), (2, 2, [0, 2, 1, 1, 2, 3]), (4, 4, [0, 2, 1, 1, 2, 3])] {
            guard let cell = ordinal[row * surface.cellCols + col] else { return XCTFail("cell (\(row), \(col)) is not drawn") }
            XCTAssertEqual(mesh.indices[6 * cell ..< 6 * cell + 6].map { Int($0) - 4 * cell }, order, "cell (\(row), \(col))")
        }
    }

    // MARK: Mesh

    func testTrianglesCounterClockwiseFromAbove() {
        let surface = makeSurface(smallPlan(half: 8)) { row, col in self.roughM(row, col) }
        let mesh = Flight3DTerrainBuilder.mesh(surface, palette: day)
        XCTAssertEqual(mesh.indices.count, 6 * 16 * 16)
        let halfCellM2 = surface.cellEastM * surface.cellNorthM / 2
        for triangle in 0 ..< mesh.indices.count / 3 {
            let a = vertex(mesh, Int(mesh.indices[3 * triangle]))
            let b = vertex(mesh, Int(mesh.indices[3 * triangle + 1]))
            let c = vertex(mesh, Int(mesh.indices[3 * triangle + 2]))
            let signedAreaM2 = ((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2
            XCTAssertEqual(signedAreaM2, halfCellM2, accuracy: halfCellM2 * 1e-4,
                           "triangle \(triangle): counter-clockwise with x east and y north, and half a cell")
        }
    }

    func testFourVerticesPerCellCarryRawValueInAux() {
        let surface = makeSurface(smallPlan(half: 8)) { row, col in (row + 3 * col) % 11 == 0 ? nil : self.roughM(row, col) }
        let mesh = Flight3DTerrainBuilder.mesh(surface, palette: day)
        let ordinal = ordinals(surface)
        let drawn = ordinal.compactMap { $0 }.count
        XCTAssertTrue(drawn > 200 && drawn < 256, "the fixture has cells with data and cells without: \(drawn)")
        XCTAssertEqual(mesh.vertices.count, drawn * 4 * Flight3DLimits.vertexFloats)
        XCTAssertEqual(mesh.vertexCount, drawn * 4, "four vertices a cell: aux differs from cell to cell, so none is shared")
        XCTAssertEqual(mesh.indices.count, drawn * 6)

        for row in 0 ..< surface.cellRows {
            for col in 0 ..< surface.cellCols {
                guard let cell = ordinal[row * surface.cellCols + col] else { continue }
                let corners = [(row, col), (row, col + 1), (row + 1, col), (row + 1, col + 1)]       // NW, NE, SW, SE
                for (k, corner) in corners.enumerated() {
                    let v = vertex(mesh, 4 * cell + k)
                    XCTAssertEqual(v.aux, rawM(surface, row, col), "the cell's RAW value, not the corner's height")
                    XCTAssertEqual(v.x, Double(Float(surface.westX + Double(corner.1) * surface.cellEastM)))
                    XCTAssertEqual(v.y, Double(Float(surface.northY - Double(corner.0) * surface.cellNorthM)))
                    XCTAssertEqual(v.color.a, 1, "terrain is opaque")
                }
                let own = mesh.indices[6 * cell ..< 6 * cell + 6].map { Int($0) }
                XCTAssertEqual(Set(own), Set(4 * cell ..< 4 * cell + 4), "a cell's triangles use its own four vertices")
            }
        }
        XCTAssertEqual(mesh, Flight3DTerrainBuilder.mesh(surface, palette: day), "the same surface gives the same mesh")
    }

    func testNoTriangleForNoDataCellAndFlags() throws {
        // A one-cell gap in the middle of data: all four of its corners have a height from its neighbours, and
        // it is still not drawn. Nobody measured it, and it has no raw value for the colouring to test.
        let holed = makeSurface(smallPlan(half: 3)) { row, col in row == 2 && col == 2 ? nil : 300 }
        for (i, j) in [(2, 2), (2, 3), (3, 2), (3, 3)] { XCTAssertEqual(cornerM(holed, i, j), 300) }
        let holedMesh = Flight3DTerrainBuilder.mesh(holed, palette: day)
        XCTAssertEqual(holedMesh.vertexCount, 35 * 4)
        XCTAssertEqual(holedMesh.indices.count, 35 * 6)
        let gap = centre(holed, 2, 2)
        XCTAssertNil(holed.heightM(x: gap.x, y: gap.y))
        XCTAssertNil(holed.rawCellM(x: gap.x, y: gap.y))
        XCTAssertTrue(holed.hasAnyData)
        XCTAssertTrue(holed.hasMissingData)
        XCTAssertTrue(holedMesh.vertices.allSatisfy { $0.isFinite }, "no NaN ever reaches a vertex buffer")
        let whole = makeSurface(smallPlan(half: 3)) { _, _ in 300 }
        XCTAssertTrue(whole.hasAnyData)
        XCTAssertFalse(whole.hasMissingData)

        // The grid's own south-west corner: only the north-east quarter of the block is inside the grid.
        let plan = Flight3DTestSupport.plan(centre: F3Coord(latDeg: 24, lonDeg: -125))
        let surface = Flight3DTerrainBuilder.surface(window: try Flight3DTestSupport.terrainWindow(plan: plan), plan: plan)
        XCTAssertTrue(surface.hasAnyData)
        XCTAssertTrue(surface.hasMissingData)
        for row in 0 ..< surface.cellRows {
            for col in 0 ..< surface.cellCols {
                XCTAssertEqual(rawM(surface, row, col).isFinite, row < plan.halfRows && col >= plan.halfCols, "cell (\(row), \(col))")
            }
        }
        let mesh = Flight3DTerrainBuilder.mesh(surface, palette: day)
        XCTAssertEqual(mesh.indices.count, 6 * plan.halfRows * plan.halfCols, "two triangles for each cell inside the grid and none outside")
        XCTAssertEqual(mesh.vertexCount, 4 * plan.halfRows * plan.halfCols)
        for n in 0 ..< mesh.vertexCount {
            let v = vertex(mesh, n)
            XCTAssertTrue(v.x >= 0 && v.y >= 0 && v.z.isFinite && v.aux.isFinite, "vertex \(n) lies outside the grid")
        }
        XCTAssertNotNil(surface.heightM(x: 5_000, y: 5_000))
        XCTAssertNil(surface.heightM(x: -5_000, y: 5_000), "west of the grid")
        XCTAssertNil(surface.heightM(x: 5_000, y: -5_000), "south of the grid")
    }

    func testWholeWindowOutsideGridHasNoData() throws {
        let plan = Flight3DTestSupport.plan(centre: F3Coord(latDeg: 61.2, lonDeg: -149.9))
        let check: (Flight3DTerrainSurface, String) -> Void = { surface, name in
            XCTAssertFalse(surface.hasAnyData, name)
            XCTAssertTrue(surface.hasMissingData, name)
            XCTAssertEqual(surface.lowestM, 0, name)
            XCTAssertEqual(surface.highestM, 0, name)
            XCTAssertTrue(surface.rawM.allSatisfy { $0.isNaN } && surface.cornerM.allSatisfy { $0.isNaN }, name)
            XCTAssertEqual(surface.cellRows, 2 * plan.halfRows, "\(name): the block keeps its size, so the ground grid spacing is still known")
            XCTAssertGreaterThan(surface.cellEastM, 0, name)
            XCTAssertEqual(Flight3DTerrainBuilder.mesh(surface, palette: self.day), .empty, name)
            XCTAssertNil(surface.heightM(x: 0, y: 0), name)
            XCTAssertNil(surface.rawCellM(x: 0, y: 0), name)
            let around = [F3Point2(x: -9_000, y: -9_000), F3Point2(x: 9_000, y: -9_000), F3Point2(x: 0, y: 9_000)]
            XCTAssertNil(surface.extremesM(ring: around), name)
            XCTAssertFalse(surface.hides(eye: F3Vec3(x: -9_000, y: 0, z: -500), point: F3Vec3(x: 9_000, y: 0, z: -500)),
                           "\(name): where there is no surface nothing is hidden")
        }
        check(makeSurface(plan) { _, _ in nil }, "synthetic")
        check(Flight3DTerrainBuilder.surface(window: try Flight3DTestSupport.terrainWindow(plan: plan), plan: plan), "Anchorage, outside the bundled grid")
    }

    func testHillshadeFlatIsOneAndFacesDiffer() {
        let plan = smallPlan(half: 3)
        let flat = makeSurface(plan) { _, _ in 500 }
        let flatMesh = Flight3DTerrainBuilder.mesh(flat, palette: day)
        XCTAssertEqual(flatMesh.vertexCount, 36 * 4)
        for n in 0 ..< flatMesh.vertexCount {
            XCTAssertEqual(vertex(flatMesh, n).color, day.terrainTint(heightM: 500), "flat ground keeps its tint: shade exactly 1")
        }

        // Two even slopes of the same steepness: one faces the light (north-west), one faces away.
        let risingSouthEast = makeSurface(plan) { row, col in 1_000 + 50 * Double(row + col) }
        let risingNorthWest = makeSurface(plan) { row, col in 1_000 + 50 * Double(10 - row - col) }
        let east = 50 / risingSouthEast.cellEastM, north = 50 / risingSouthEast.cellNorthM
        let lit = expectedShade(gx: east, gy: -north), shaded = expectedShade(gx: -east, gy: north)
        XCTAssertGreaterThan(lit, 1.05, "a slope facing the light is brighter than flat ground")
        XCTAssertLessThan(shaded, 0.95, "a slope facing away is darker")
        for (surface, shade, name) in [(risingSouthEast, lit, "lit"), (risingNorthWest, shaded, "shaded")] {
            let mesh = Flight3DTerrainBuilder.mesh(surface, palette: day)
            for n in 0 ..< mesh.vertexCount {
                let v = vertex(mesh, n)
                let want = day.terrainTint(heightM: v.z).scaled(Float(shade))
                // One shade over the whole plane: the one-sided differences at the block's edge see the same slope.
                XCTAssertEqual(v.color.r, want.r, accuracy: 1e-5, "\(name) vertex \(n)")
                XCTAssertEqual(v.color.g, want.g, accuracy: 1e-5, "\(name) vertex \(n)")
                XCTAssertEqual(v.color.b, want.b, accuracy: 1e-5, "\(name) vertex \(n)")
            }
        }

        // The colour belongs to the corner: the up to four cells that meet there agree, so there is no seam.
        let rough = makeSurface(smallPlan(half: 8)) { row, col in (row + 3 * col) % 11 == 0 ? nil : self.roughM(row, col) }
        let mesh = Flight3DTerrainBuilder.mesh(rough, palette: Flight3DPalette.make(.night))
        var seen: [Int: Flight3DColor] = [:]
        let ordinal = ordinals(rough)
        for row in 0 ..< rough.cellRows {
            for col in 0 ..< rough.cellCols {
                guard let cell = ordinal[row * rough.cellCols + col] else { continue }
                for (k, corner) in [(row, col), (row, col + 1), (row + 1, col), (row + 1, col + 1)].enumerated() {
                    let color = vertex(mesh, 4 * cell + k).color
                    let key = corner.0 * (rough.cellCols + 1) + corner.1
                    XCTAssertEqual(seen[key] ?? color, color, "corner \(corner) has two colours")
                    XCTAssertTrue(Flight3DPalette.passesNightRule(color), "a shaded night tint still holds no green or blue")
                    seen[key] = color
                }
            }
        }
        XCTAssertGreaterThan(Set(seen.values.map { $0.r }).count, 20, "rough ground is not one flat colour")
    }

    /// The hillshade of section 5.4, written out again: n = normalize(-4 gx, -4 gy, 1), L = (-0.5, 0.5, 0.7071).
    private func expectedShade(gx: Double, gy: Double) -> Double {
        let nx = -4 * gx, ny = -4 * gy
        let dot = (-0.5 * nx + 0.5 * ny + 0.7071) / (nx * nx + ny * ny + 1).squareRoot()
        return min(max(0.45 + 0.55 * dot / 0.7071, 0.30), 1.20)
    }

    func testNoExaggerationOfGeometry() {
        XCTAssertNotEqual(Flight3DLimits.hillshadeHorizontalGain, 1, "the lighting IS steepened, which is what must not reach a vertex")
        let surface = makeSurface(smallPlan(half: 8)) { row, col in self.roughM(row, col) }
        let mesh = Flight3DTerrainBuilder.mesh(surface, palette: day)
        let ordinal = ordinals(surface)
        var highest = -Double.infinity
        for row in 0 ..< surface.cellRows {
            for col in 0 ..< surface.cellCols {
                guard let cell = ordinal[row * surface.cellCols + col] else { return XCTFail("every cell of this fixture has data") }
                for (k, corner) in [(row, col), (row, col + 1), (row + 1, col), (row + 1, col + 1)].enumerated() {
                    let v = vertex(mesh, 4 * cell + k)
                    XCTAssertEqual(v.z, Double(cornerM(surface, corner.0, corner.1)), "vertex z is the corner maximum in metres, unscaled")
                    highest = max(highest, v.z)
                }
            }
        }
        XCTAssertEqual(highest, surface.highestM)
        XCTAssertEqual(highest, 2_400, "the fixture's highest cell, exactly")
    }

    func testHidesBehindRidgeNotInFront() {
        // A north-south ridge one cell wide, 2,000 m, in flat ground at 0.
        let ridge = makeSurface(smallPlan(half: 3)) { _, col in col == 3 ? 2_000 : 0 }
        let e = ridge.cellEastM
        let y = ridge.northY - 2.5 * ridge.cellNorthM
        let westSide = ridge.westX + 0.5 * e, alsoWest = ridge.westX + 1.5 * e, eastSide = ridge.westX + 5.5 * e
        let eye = F3Vec3(x: westSide, y: y, z: 500)
        XCTAssertTrue(ridge.hides(eye: eye, point: F3Vec3(x: eastSide, y: y, z: 500)), "behind the ridge")
        XCTAssertFalse(ridge.hides(eye: eye, point: F3Vec3(x: alsoWest, y: y, z: 500)), "in front of it")
        XCTAssertFalse(ridge.hides(eye: F3Vec3(x: westSide, y: y, z: 2_500), point: F3Vec3(x: eastSide, y: y, z: 2_500)),
                       "a line that clears the crest is not hidden")
        XCTAssertFalse(ridge.hides(eye: eye, point: F3Vec3(x: eye.x, y: eye.y, z: -100)), "straight down there is nothing in between")

        // A contact standing on the near slope is seen; the ground it stands on does not hide it.
        let onSlopeX = ridge.westX + 2.5 * e
        let onSlope = F3Vec3(x: onSlopeX, y: y, z: ridge.heightM(x: onSlopeX, y: y) ?? -1)
        XCTAssertEqual(onSlope.z, 1_000, accuracy: 1e-6)
        XCTAssertFalse(ridge.hides(eye: eye, point: onSlope))

        // Only more than a metre under the surface counts.
        let flatEyeX = ridge.westX + 0.25 * e, flatPointX = ridge.westX + 1.75 * e
        XCTAssertFalse(ridge.hides(eye: F3Vec3(x: flatEyeX, y: y, z: -0.5), point: F3Vec3(x: flatPointX, y: y, z: -0.5)))
        XCTAssertTrue(ridge.hides(eye: F3Vec3(x: flatEyeX, y: y, z: -2), point: F3Vec3(x: flatPointX, y: y, z: -2)))

        // Off the block there is no surface to hide behind.
        let far = ridge.westX - 50_000
        XCTAssertFalse(ridge.hides(eye: F3Vec3(x: far, y: y, z: -500), point: F3Vec3(x: far + 2_000, y: y, z: -500)))

        // The longest line a scene has still finds a one-cell ridge: the samples are capped at 128, not the search.
        let plan = makePlan(F3Coord(latDeg: 40, lonDeg: -100))
        let wide = makeSurface(plan) { _, col in col == plan.halfCols + 40 ? 2_000 : 0 }
        let wideY = 321.0
        let from = F3Vec3(x: wide.westX + 100, y: wideY, z: 300), to = F3Vec3(x: -wide.westX - 100, y: wideY, z: 300)
        XCTAssertGreaterThan((to.x - from.x) / wide.cellEastM, 128, "the line crosses more cells than there are samples")
        XCTAssertTrue(wide.hides(eye: from, point: to))
        XCTAssertFalse(wide.hides(eye: from, point: F3Vec3(x: 0, y: wideY, z: 300)), "short of the ridge")
    }

    func testExtremesOverRing() throws {
        // An even slope rising to the east: cell column c is 100 (c + 1) m.
        let slope = makeSurface(smallPlan(half: 4)) { _, col in 100 * Double(col + 1) }
        let onSlope = try XCTUnwrap(slope.extremesM(ring: ring(slope, rows: 2 ... 5, cols: 2 ... 4)))
        XCTAssertEqual(onSlope.lowestM, 300, "the lowest RAW cell under the ring")
        XCTAssertEqual(onSlope.highestM, 600, "the highest corner: the ring's east edge is shared with the 600 m column outside it")
        XCTAssertGreaterThan(onSlope.highestM, 500, "a raw-only answer would stop at the ring's own highest cell")

        // A valley one cell wide: the floor cell is 0, but every one of its corners is 100.
        let valley = makeSurface(smallPlan(half: 4)) { _, col in 100 * Double(abs(col - 3)) }
        let floor = try XCTUnwrap(valley.extremesM(ring: ring(valley, rows: 2 ... 5, cols: 3 ... 3)))
        XCTAssertEqual(floor.lowestM, 0, "the raw floor, which a corner-only answer (100) would miss")
        XCTAssertEqual(floor.highestM, 100)
        let lowestCorner = (2 ... 6).flatMap { i in (3 ... 4).map { j in cornerM(valley, i, j) } }.min()
        XCTAssertEqual(lowestCorner, 100)

        // Winding and a repeated closing point change nothing.
        var closed = ring(slope, rows: 2 ... 5, cols: 2 ... 4)
        closed.append(closed[0])
        XCTAssertTrue(try XCTUnwrap(slope.extremesM(ring: closed)) == onSlope)
        XCTAssertTrue(try XCTUnwrap(slope.extremesM(ring: closed.reversed())) == onSlope)

        // A ring smaller than a cell holds no cell centre: the cells under its vertices still count.
        let corner = F3Point2(x: slope.westX + 6 * slope.cellEastM, y: slope.northY - 3 * slope.cellNorthM)
        let tiny = [F3Point2(x: corner.x + 10, y: corner.y - 10), F3Point2(x: corner.x + 60, y: corner.y - 10),
                    F3Point2(x: corner.x + 10, y: corner.y - 60)]
        XCTAssertFalse(Flight3DPolygon.contains(centre(slope, 3, 6), ring: tiny))
        let under = try XCTUnwrap(slope.extremesM(ring: tiny))
        XCTAssertEqual(under.lowestM, 700)
        XCTAssertEqual(under.highestM, 800)

        // A ring that reaches past the block is clipped to it; one that misses it, or lies on no data, has no answer.
        let all = [F3Point2(x: -1e6, y: -1e6), F3Point2(x: 1e6, y: -1e6), F3Point2(x: 1e6, y: 1e6), F3Point2(x: -1e6, y: 1e6)]
        let whole = try XCTUnwrap(slope.extremesM(ring: all))
        XCTAssertEqual(whole.lowestM, slope.lowestM)
        XCTAssertEqual(whole.highestM, slope.highestM)
        XCTAssertEqual(whole.lowestM, 100)
        XCTAssertEqual(whole.highestM, 900, "the apron column beyond the east edge raises the last corners")
        let outside = all.map { F3Point2(x: $0.x + 3e6, y: $0.y) }
        XCTAssertNil(slope.extremesM(ring: outside))
        XCTAssertNil(slope.extremesM(ring: []))
        let holed = makeSurface(smallPlan(half: 4)) { row, col in (2 ... 5).contains(row) && (2 ... 4).contains(col) ? nil : 250 }
        XCTAssertNil(holed.extremesM(ring: ring(holed, rows: 3 ... 4, cols: 3 ... 3)), "no cell with data under the ring")
        let partly = try XCTUnwrap(holed.extremesM(ring: ring(holed, rows: 1 ... 3, cols: 3 ... 3)))
        XCTAssertEqual(partly.lowestM, 250, "cells without data are passed over, not read as zero")
    }

    // MARK: Awareness

    private let reading = Flight3DAwarenessInput(altitudeMSLm: 3_000, marginM: 95, terrainUnderM: 1_000)

    private func awareness(_ input: Flight3DAwarenessInput?, missing: Flight3DAwarenessOff = .altitudeUntrusted,
                           drawn: Double? = 3_000, onGround: Bool = false, belowModel: Bool = false,
                           hasTerrain: Bool = true) -> Flight3DAwarenessState {
        Flight3DAwareness.evaluate(input: input, missing: missing, drawnAltitudeM: drawn, onGround: onGround,
                                   belowModel: belowModel, hasTerrain: hasTerrain)
    }

    func testAwarenessThresholdArithmetic() {
        guard case let .on(caution, warning, lowNote) = awareness(reading) else { return XCTFail("airborne with a reading: on") }
        XCTAssertEqual(warning, 2_874.52, accuracy: 1e-9, "altitude - margin - 100 ft")
        XCTAssertEqual(caution, 2_600.2, accuracy: 1e-9, "altitude - margin - 1,000 ft")
        XCTAssertFalse(lowNote)

        // The thresholds are the READING's, whatever altitude the aircraft is drawn at (within the agreement).
        XCTAssertEqual(awareness(reading, drawn: 3_020), awareness(reading, drawn: 2_980))
        // A worse fix widens the margin and colours more terrain, never less.
        let vague = Flight3DAwarenessInput(altitudeMSLm: 3_000, marginM: 195, terrainUnderM: 1_000)
        guard case let .on(vagueCaution, vagueWarning, _) = awareness(vague) else { return XCTFail("still on") }
        XCTAssertEqual(vagueWarning, warning - 100, accuracy: 1e-9)
        XCTAssertEqual(vagueCaution, caution - 100, accuracy: 1e-9)
    }

    func testAwarenessOffReasonsInOrder() {
        XCTAssertEqual(awareness(nil, missing: .noAccuracy, drawn: nil, onGround: true, belowModel: true, hasTerrain: false),
                       .off(.noTerrain), "no terrain comes first: there is nothing to colour")
        for missing in [Flight3DAwarenessOff.noAccuracy, .noAltitude, .altitudeUntrusted] {
            XCTAssertEqual(awareness(nil, missing: missing, drawn: 9_999, onGround: true, belowModel: true), .off(missing),
                           "without a reading the reason is the one the ownship sample carries")
        }
        XCTAssertEqual(awareness(reading, drawn: 3_500, onGround: true, belowModel: true), .off(.sourcesDisagree),
                       "disagreeing sources come before the ground and below-model states")
        XCTAssertEqual(awareness(reading, drawn: nil, onGround: true, belowModel: true), .off(.noAltitude),
                       "a reading with no drawn altitude to agree with is not used")
        XCTAssertEqual(awareness(reading, onGround: true, belowModel: true), .off(.onGround))
        XCTAssertEqual(awareness(reading, belowModel: true), .off(.belowModel))
        guard case .on = awareness(reading) else { return XCTFail("nothing is wrong: on") }
    }

    func testAwarenessOffWhenDrawnAltitudeDisagrees() {
        XCTAssertEqual(awareness(reading, drawn: 3_031), .off(.sourcesDisagree))
        XCTAssertEqual(awareness(reading, drawn: 2_969), .off(.sourcesDisagree))
        for drawn in [3_029.0, 2_971.0, 3_030.0, 2_970.0] {
            guard case .on = awareness(reading, drawn: drawn) else { return XCTFail("within 30 m the sources agree: \(drawn)") }
        }
        XCTAssertEqual(Flight3DLimits.awarenessAgreementM, 30)
    }

    func testLowNoteBelowOneThousandConservative() {
        // altitude - terrain - margin, all metres, against 304.8 m (1,000 ft).
        let low = Flight3DAwarenessInput(altitudeMSLm: 1_345, marginM: 95, terrainUnderM: 1_000)          // 250 m
        let clear = Flight3DAwarenessInput(altitudeMSLm: 1_445, marginM: 95, terrainUnderM: 1_000)        // 350 m
        guard case let .on(_, _, lowNote) = awareness(low, drawn: 1_345) else { return XCTFail("on") }
        XCTAssertTrue(lowNote, "250 m of conservative clearance is under 1,000 ft")
        guard case let .on(_, _, clearNote) = awareness(clear, drawn: 1_445) else { return XCTFail("on") }
        XCTAssertFalse(clearNote, "350 m is not")
        XCTAssertEqual(Flight3DLimits.lowNoteBelowConservativeAglM, 304.8, "the constant is metres, like the three it is compared with")

        let justUnder = Flight3DAwarenessInput(altitudeMSLm: 1_399.7, marginM: 95, terrainUnderM: 1_000)  // 304.7 m
        guard case let .on(_, _, edgeNote) = awareness(justUnder, drawn: 1_399.7) else { return XCTFail("on") }
        XCTAssertTrue(edgeNote)
    }

    // MARK: Caps

    func testMeshWithinCaps() {
        // The widest block of the bundled grid (its north edge), every cell with data.
        let plan = makePlan(F3Coord(latDeg: 50, lonDeg: -100))
        let mesh = Flight3DTerrainBuilder.mesh(makeSurface(plan) { row, col in self.roughM(row, col) }, palette: day)
        XCTAssertEqual(mesh.vertexCount, 4 * 22_560)
        XCTAssertEqual(mesh.indices.count, 6 * 22_560)
        XCTAssertLessThanOrEqual(mesh.vertexCount, Flight3DLimits.maxTerrainVertices)
        XCTAssertLessThanOrEqual(mesh.indices.count, Flight3DLimits.maxTerrainIndices)
        XCTAssertEqual(mesh.indices.max().map { Int($0) }, mesh.vertexCount - 1, "every index names a vertex of this mesh")

        // A finer grid fills the caps exactly and never passes them; its cells are half the size.
        let fineGrid = Flight3DTestSupport.GridHeader(latMaxDeg: 50, lonMinDeg: -125, cellsPerDegree: 120, rows: 3_120,
                                                      cols: 7_080, noData: -32_768)
        let finePlan = makePlan(F3Coord(latDeg: 50, lonDeg: -100), cellsPerDegree: 120)
        let fine = makeSurface(finePlan, grid: fineGrid) { _, _ in 10 }
        XCTAssertEqual(fine.cellNorthM, Flight3DGeo.metersPerDegreeLat / 120, accuracy: 1e-9, "the cell size follows the window, never an assumed 60")
        let fineMesh = Flight3DTerrainBuilder.mesh(fine, palette: day)
        XCTAssertEqual(fine.cellRows * fine.cellCols, Flight3DLimits.maxTerrainCells)
        XCTAssertEqual(fineMesh.vertexCount, Flight3DLimits.maxTerrainVertices)
        XCTAssertEqual(fineMesh.indices.count, Flight3DLimits.maxTerrainIndices)
    }

    // MARK: Release-only: the guards behind the asserts

    #if !DEBUG
    /// In a debug build each of these inputs stops at its assert. In a release build the guard beside it must
    /// give the documented fallback and never trap.
    func testReleaseFallbacksNeverTrap() {
        let lost = makePlan(F3Coord(latDeg: .nan, lonDeg: .infinity))
        XCTAssertEqual(lost.cornerRow, 0, "a centre that is not a number is planned at the grid's north-west corner")
        XCTAssertEqual(lost.cornerCol, 0)
        let noGrid = Flight3DTerrainPlan.make(centre: Flight3DTestSupport.klax, latMaxDeg: .nan, lonMinDeg: -125, cellsPerDegree: 0)
        XCTAssertEqual(noGrid.halfRows, Flight3DLimits.terrainHalfRows)
        XCTAssertEqual(Flight3DGeo.distanceNm(noGrid.anchor, Flight3DTestSupport.klax), 0, accuracy: 1, "still anchored at the centre")

        var broken = Flight3DTestSupport.syntheticWindow(plan: smallPlan(half: 3)) { _, _ in 100 }
        broken.cellsPerDegree = 0
        let empty = Flight3DTerrainBuilder.surface(window: broken, plan: smallPlan(half: 3))
        XCTAssertFalse(empty.hasAnyData, "a window that cannot be placed is not drawn")
        XCTAssertGreaterThan(empty.cellEastM, 0)
        var short = Flight3DTestSupport.syntheticWindow(plan: smallPlan(half: 3)) { _, _ in 100 }
        short.heightsM.removeLast()
        XCTAssertNil(short.cellM(row: short.rowStart, col: short.colStart))

        var huge = smallPlan(half: 3)
        huge.halfRows = 10_000
        huge.halfCols = 10_000
        let capped = Flight3DTerrainBuilder.surface(window: broken, plan: huge)
        XCTAssertEqual(capped.cellRows, 2 * Flight3DLimits.terrainHalfRows)
        XCTAssertEqual(capped.cellCols, 2 * Flight3DLimits.terrainMaxHalfCols)

        let flat = makeSurface(smallPlan(half: 3)) { _, _ in 100 }
        XCTAssertNil(flat.heightM(x: .nan, y: 0))
        XCTAssertNil(flat.rawCellM(x: 0, y: .infinity))
        XCTAssertTrue(flat.splitsNWSE(row: -1, col: 99))
        XCTAssertNil(flat.extremesM(ring: [F3Point2(x: .nan, y: 0), F3Point2(x: 1, y: 0), F3Point2(x: 0, y: 1)]))
        XCTAssertFalse(flat.hides(eye: F3Vec3(x: .nan, y: 0, z: 0), point: F3Vec3(x: 0, y: 0, z: -50)))

        let torn = Flight3DTerrainSurface(frame: flat.frame, cellRows: 6, cellCols: 6, westX: flat.westX, northY: flat.northY,
                                          cellEastM: flat.cellEastM, cellNorthM: flat.cellNorthM, cornerM: [1, 2, 3], rawM: [1],
                                          lowestM: 0, highestM: 0, hasAnyData: true, hasMissingData: false)
        XCTAssertNil(torn.heightM(x: 0, y: 0), "arrays that do not match the counts are not read")
        XCTAssertEqual(Flight3DTerrainBuilder.mesh(torn, palette: day), .empty)

        let nonsense = Flight3DAwarenessInput(altitudeMSLm: .nan, marginM: 95, terrainUnderM: 0)
        XCTAssertEqual(awareness(nonsense), .off(.altitudeUntrusted))
        let negative = Flight3DAwarenessInput(altitudeMSLm: 3_000, marginM: -5, terrainUnderM: 0)
        XCTAssertEqual(awareness(negative), .off(.altitudeUntrusted))
    }
    #endif
}
