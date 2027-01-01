import Foundation

// The terrain of one scene epoch, in four steps: the plan says which cells of the elevation grid to read, the
// window holds them, the surface is what is drawn (kept on the CPU so that it can be asked questions), and the
// mesh is its triangles.
//
// The grid is a safety artifact: each cell holds the HIGHEST ground inside it. Two properties keep the picture
// on the safe side of that, and must survive every edit here:
//
//   1. Corner-max. Each corner of the drawn surface is the maximum of the cells that touch it, and inside a
//      cell the surface is a blend of that cell's own corners. So the drawn ground is never below the value of
//      the cell it covers (`testSurfaceNeverBelowRawCellOnRealGrid`).
//   2. One surface. `heightM` and the mesh builder take a cell's corners from `cellCorners` and its diagonal
//      from `splitsNWSE`. What is asked ("how high is the ground under this point") and what is drawn are the
//      same two triangles (`testHeightEqualsMeshTrianglesExactly`).
//
// Nothing is exaggerated and nothing is smoothed away: a vertex's z is its corner maximum in metres. Only the
// LIGHTING uses a horizontal gain, so that low relief still reads.

/// What a grid description must be to serve as a lattice. The plan and the surface both ask here, so the two
/// cannot disagree about a broken header.
private enum Flight3DTerrainLattice {
    /// A cell is between one arc-second and one degree across. Anything else is not an elevation grid.
    static let minCellsPerDegree = 1.0
    static let maxCellsPerDegree = 3_600.0
    static let maxAbsLatDeg = 90.0
    static let maxAbsLonDeg = 360.0
    /// The spacing (one arc-minute) taken in place of one that cannot be used. The block then has its usual
    /// size and holds no data, so airspace and traffic are still drawn around a sensible anchor.
    static let standInCellsPerDegree = 60.0
    /// Far beyond any real lattice index. Keeps a wild centre from trapping the conversion to Int or the index
    /// arithmetic after it.
    static let maxIndex = 1_000_000_000
    /// Cells read beyond the drawn block on every side. A corner on the block's edge takes its maximum from
    /// the cells just outside as well, so the surface does not depend on where the block happens to end, and
    /// the blocks of two scene epochs agree wherever they overlap.
    static let apronCells = 1

    static func isUsable(latMaxDeg: Double, lonMinDeg: Double, cellsPerDegree: Double) -> Bool {
        // Written so that a NaN fails a comparison and is refused.
        abs(latMaxDeg) <= maxAbsLatDeg && abs(lonMinDeg) <= maxAbsLonDeg
            && cellsPerDegree >= minCellsPerDegree && cellsPerDegree <= maxCellsPerDegree
    }

    /// The lattice line nearest a finite distance measured in cells.
    static func nearestIndex(_ cells: Double) -> Int {
        Int(min(max(cells.rounded(), -Double(maxIndex)), Double(maxIndex)))
    }

    static func bounded(_ index: Int) -> Int { min(max(index, -maxIndex), maxIndex) }
}

/// A rectangular block of AREA cells of the bundled grid (or a finer one later). Row 0 north, col 0 west.
/// Cell (row, col) lies between latitudes latMax - (row+1)/cpd and latMax - row/cpd and between longitudes
/// lonMin + col/cpd and lonMin + (col+1)/cpd. Its north and west edges belong to it, its south and east edges
/// to its neighbours: the floor rule of the app's own elevation lookup.
struct Flight3DTerrainWindow: Equatable, Sendable {
    static let noData: Int16 = -32_768
    var rowStart: Int                                // global cell indices of heightsM[0]; may lie outside the grid
    var colStart: Int
    var rows: Int
    var cols: Int
    var latMaxDeg: Double                            // the GRID's north edge and west edge (header values)
    var lonMinDeg: Double
    var cellsPerDegree: Double                       // 60 for the bundled grid; never assumed
    var heightsM: [Int16]                            // rows x cols, row-major; noData outside the grid

    /// Global indices. nil for noData or outside this window.
    ///
    /// Also nil everywhere when `heightsM` does not hold rows x cols values (asserted): a window of the wrong
    /// shape would put every height in the wrong place, and no terrain is better than moved terrain.
    func cellM(row: Int, col: Int) -> Double? {
        let shaped = rows > 0 && cols > 0 && heightsM.count / cols == rows && heightsM.count % cols == 0
        assert(shaped || heightsM.isEmpty, "heightsM must hold rows x cols values")
        let (r, rowOverflow) = row.subtractingReportingOverflow(rowStart)
        let (c, colOverflow) = col.subtractingReportingOverflow(colStart)
        guard shaped, !rowOverflow, !colOverflow, r >= 0, r < rows, c >= 0, c < cols else { return nil }
        let index = r * cols + c
        assert(index >= 0 && index < heightsM.count, "a cell inside a well-shaped window has a value")
        let value = heightsM[index]
        return value == Self.noData ? nil : Double(value)
    }
}

struct Flight3DTerrainPlan: Equatable, Sendable {
    var anchor: F3Coord                              // the lattice corner nearest the requested centre
    var cornerRow: Int                               // global lattice indices of the anchor: corner (i, j) is the
    var cornerCol: Int                               // NW corner of cell (i, j)
    var halfRows: Int                                // Flight3DLimits.terrainHalfRows
    var halfCols: Int                                // min(terrainMaxHalfCols, ceil(halfExtent / east cell size))
    var readRowStart: Int                            // cells to read, with a one-cell apron all round
    var readColStart: Int
    var readRows: Int
    var readCols: Int

    /// The local frame stops being invertible near a pole. The bundled grid ends at 50 N, so a centre beyond
    /// this is far outside the data and is planned as if at it: the block is empty either way.
    private static let maxCentreLatDeg = 80.0

    /// The block of cells to draw around `centre`, anchored on the lattice corner nearest it, and the block to
    /// read (one cell more all round). The plan does not know where the grid ends: a block that is partly or
    /// wholly outside it is still planned, and the cells outside read as no data.
    ///
    /// A centre that is not a number is asserted and planned at the grid's north-west corner. A grid
    /// description that cannot be a lattice (an edge that is not a coordinate, cells outside one arc-second to
    /// one degree) is asserted and replaced by a one arc-minute lattice; the surface builder refuses the same
    /// window, so the scene then has a sensible anchor and no terrain.
    static func make(centre: F3Coord, latMaxDeg: Double, lonMinDeg: Double, cellsPerDegree: Double) -> Flight3DTerrainPlan {
        let usable = Flight3DTerrainLattice.isUsable(latMaxDeg: latMaxDeg, lonMinDeg: lonMinDeg, cellsPerDegree: cellsPerDegree)
        let finite = centre.latDeg.isFinite && centre.lonDeg.isFinite
        assert(usable, "the grid header must describe a lattice")
        assert(finite, "a non-finite centre must not reach the core")
        let latMax = usable ? latMaxDeg : 0, lonMin = usable ? lonMinDeg : 0
        let cpd = usable ? cellsPerDegree : Flight3DTerrainLattice.standInCellsPerDegree
        let lat = min(max(finite ? centre.latDeg : latMax, -maxCentreLatDeg), maxCentreLatDeg)
        let lon = finite ? centre.lonDeg : lonMin

        let cornerRow = Flight3DTerrainLattice.nearestIndex((latMax - lat) * cpd)
        let cornerCol = Flight3DTerrainLattice.nearestIndex((lon - lonMin) * cpd)
        let anchor = F3Coord(latDeg: latMax - Double(cornerRow) / cpd, lonDeg: lonMin + Double(cornerCol) / cpd)
        // The east cell size comes from the frame itself, so the plan and the surface cannot differ on it.
        let cellEastM = Flight3DLocalFrame(anchor: anchor).metersPerDegreeLon / cpd
        let wantedCols = (Flight3DLimits.terrainHalfExtentNm * Flight3DGeo.metersPerNm / cellEastM).rounded(.up)
        let halfCols = Int(min(max(wantedCols, 1), Double(Flight3DLimits.terrainMaxHalfCols)))
        let halfRows = Flight3DLimits.terrainHalfRows
        let apronCells = Flight3DTerrainLattice.apronCells

        let plan = Flight3DTerrainPlan(
            anchor: anchor, cornerRow: cornerRow, cornerCol: cornerCol, halfRows: halfRows, halfCols: halfCols,
            readRowStart: cornerRow - halfRows - apronCells, readColStart: cornerCol - halfCols - apronCells,
            readRows: 2 * (halfRows + apronCells), readCols: 2 * (halfCols + apronCells))
        assert(4 * halfRows * halfCols <= Flight3DLimits.maxTerrainCells, "the drawn block fits the terrain buffers")
        assert(abs(anchor.latDeg - lat) * cpd <= 0.5 + 1.0e-6, "the anchor is the lattice corner nearest the centre")
        return plan
    }
}

/// The drawn surface, kept on the CPU. `heightM` evaluates the SAME two triangles per cell that the mesh draws.
///
/// A cell is drawn when it has data; its four corners are then finite, because each is a maximum that
/// includes the cell itself. A cell without data is not drawn and has no height, even where its neighbours
/// give it four finite corners: a surface over it would claim a height nobody measured, and it would carry no
/// raw value for the awareness colouring to test.
///
/// ⚠️ Cells are addressed here by LOCAL row and column (0 at the block's north and west edge), not by the
/// grid's global indices.
///
/// ⚠️ A surface put together by hand must keep the corner-max property: no corner of a cell with data below
/// that cell's value. The queries assert it, since everything drawn against the ground relies on it.
struct Flight3DTerrainSurface: Sendable {
    let frame: Flight3DLocalFrame
    let cellRows: Int                                // 2 x halfRows
    let cellCols: Int                                // 2 x halfCols
    let westX: Double                                // world x of the west edge, world y of the north edge
    let northY: Double
    let cellEastM: Double
    let cellNorthM: Double
    let cornerM: [Float]                             // (cellRows+1) x (cellCols+1), corner maxima; NaN = no data
    let rawM: [Float]                                // cellRows x cellCols raw cell values; NaN = no data
    let lowestM: Double                              // over cells with data; 0 when none
    let highestM: Double
    let hasAnyData: Bool
    let hasMissingData: Bool

    /// The most samples one line-of-sight test takes: it runs for every contact in every drawn frame.
    private static let maxHideSamples = 128
    /// How far under the surface a sample must be before the line counts as hidden. A contact on the ground
    /// sits ON the surface, and rounding must not hide it behind the ground it stands on.
    private static let hideDepthM = 1.0

    /// true: the cell is split along NW-SE; false: along NE-SW. Rule: the diagonal whose two corner heights
    /// differ least; a tie takes NW-SE. The mesh builder and `heightM` both call this.
    ///
    /// Local indices. A cell outside the block is asserted and answers the tie (true).
    func splitsNWSE(row: Int, col: Int) -> Bool {
        let inside = isWellFormed && row >= 0 && row < cellRows && col >= 0 && col < cellCols
        assert(inside, "splitsNWSE is asked about a cell of this block")
        guard inside else { return true }
        let north = row * (cellCols + 1) + col, south = north + cellCols + 1
        assert(south + 1 < cornerM.count, "a cell inside the block has its four corners in the array")
        // Written as "not greater" so that a corner without data answers the tie as well.
        return !(abs(cornerM[north] - cornerM[south + 1]) > abs(cornerM[north + 1] - cornerM[south]))
    }

    /// Height of the drawn surface under a world point; nil off the block or in a cell that is not drawn (no
    /// data, or a corner without data). A caller that needs a number there draws at `lowestM`.
    ///
    /// The answer is kept inside the range of the triangle's three corners. Mathematically it always is;
    /// the clamp stops rounding from returning a hair less than the cell's own value, which would break the
    /// one promise this type makes. A point that is not a number is asserted and answers nil.
    func heightM(x: Double, y: Double) -> Double? {
        assert(x.isFinite && y.isFinite, "a non-finite point must not reach the core")
        guard let at = locate(x: x, y: y), let corners = cellCorners(row: at.row, col: at.col) else { return nil }
        let nw = Double(corners.nw), ne = Double(corners.ne), sw = Double(corners.sw), se = Double(corners.se)
        let u = at.u, v = at.v
        let height: Double
        if splitsNWSE(row: at.row, col: at.col) {
            height = u >= v ? Self.kept(nw + u * (ne - nw) + v * (se - ne), within: nw, ne, se)
                            : Self.kept(nw + v * (sw - nw) + u * (se - sw), within: nw, sw, se)
        } else {
            height = u + v <= 1 ? Self.kept(nw + u * (ne - nw) + v * (sw - nw), within: nw, ne, sw)
                                : Self.kept(se + (1 - u) * (sw - se) + (1 - v) * (ne - se), within: se, sw, ne)
        }
        assert(height >= Double(rawM[at.row * cellCols + at.col]), "the drawn surface is never below the cell it covers")
        return height
    }

    /// Raw cell value under a world point (the containing-cell rule of the app's elevation lookup).
    /// nil off the block and in a cell without data. A point that is not a number is asserted and answers nil.
    func rawCellM(x: Double, y: Double) -> Double? {
        assert(x.isFinite && y.isFinite, "a non-finite point must not reach the core")
        guard let at = locate(x: x, y: y) else { return nil }
        let value = rawM[at.row * cellCols + at.col]
        assert(value.isNaN || value.isFinite, "a cell holds a height or nothing")
        return value.isFinite ? Double(value) : nil
    }

    /// Over the cells whose centre lies inside `ring` plus the cells under each ring vertex: the lowest RAW cell
    /// value and the highest drawn corner height (the outer envelope on both sides). nil when no such cell has
    /// data. Bounded by the block size.
    ///
    /// Why raw below and corners above: an AGL floor is drawn from `lowestM` and an AGL ceiling from
    /// `highestM`, and the volume must contain every place the limit could be. The raw minimum is never above
    /// the lowest drawn corner, the corner maximum never below the highest raw cell. The cells under the
    /// vertices are added because a ring smaller than a cell holds no cell centre at all.
    /// The caller bounds the ring (`Flight3DLimits.maxRingVertices`); the cells tried are at most the block.
    /// A ring point that is not a number is asserted and answers nil.
    func extremesM(ring: [F3Point2]) -> (lowestM: Double, highestM: Double)? {
        let finite = ring.allSatisfy { $0.x.isFinite && $0.y.isFinite }
        assert(finite, "a non-finite ring point must not reach the core")
        guard finite, isWellFormed, let first = ring.first else { return nil }
        var found = (lowestM: Double.infinity, highestM: -Double.infinity)
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in ring {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
            if let at = locate(x: point.x, y: point.y) { include(row: at.row, col: at.col, into: &found) }
        }
        let cols = Self.cellSpan(from: (minX - westX) / cellEastM, to: (maxX - westX) / cellEastM, count: cellCols)
        let rows = Self.cellSpan(from: (northY - maxY) / cellNorthM, to: (northY - minY) / cellNorthM, count: cellRows)
        for row in rows {
            for col in cols {
                let centre = F3Point2(x: westX + (Double(col) + 0.5) * cellEastM,
                                      y: northY - (Double(row) + 0.5) * cellNorthM)
                if Flight3DPolygon.contains(centre, ring: ring) { include(row: row, col: col, into: &found) }
            }
        }
        guard found.lowestM <= found.highestM else { return nil }
        assert(found.lowestM.isFinite && found.highestM.isFinite, "the extremes of cells with data are heights")
        return found
    }

    /// True when the straight segment from eye to point dips under the drawn surface. One sample per cell
    /// crossed, at most 128 samples.
    ///
    /// The samples lie strictly between the two ends, so neither the eye nor the point itself can hide the
    /// point, and a sample counts only when it is more than a metre under the surface. Where the surface has
    /// no height (off the block, no data) nothing hides. An end that is not a number is asserted and answers
    /// false: the contact is then drawn as plainly visible, which is the state that claims least.
    func hides(eye: F3Vec3, point: F3Vec3) -> Bool {
        let finite = eye.x.isFinite && eye.y.isFinite && eye.z.isFinite
            && point.x.isFinite && point.y.isFinite && point.z.isFinite
        assert(finite, "a non-finite end must not reach the core")
        guard finite, isWellFormed else { return false }
        let dx = point.x - eye.x, dy = point.y - eye.y, dz = point.z - eye.z
        let cellsCrossed = ((dx * dx + dy * dy).squareRoot() / min(cellEastM, cellNorthM)).rounded(.up)
        let samples = Int(min(cellsCrossed, Double(Self.maxHideSamples)))
        assert(samples >= 0 && samples <= Self.maxHideSamples, "the sample count is capped")
        for k in 0 ..< min(samples, Self.maxHideSamples) {
            let t = Double(k + 1) / Double(samples + 1)
            guard let ground = heightM(x: eye.x + dx * t, y: eye.y + dy * t) else { continue }
            if eye.z + dz * t < ground - Self.hideDepthM { return true }
        }
        return false
    }

    // MARK: Shared by the queries and the mesh builder

    /// The arrays have the sizes the counts promise, the counts are within the terrain caps and the cells have
    /// a size. Every query and the mesh builder check it first, so a surface put together by hand with the
    /// wrong sizes answers "no terrain" instead of reading past an array.
    fileprivate var isWellFormed: Bool {
        cellRows >= 0 && cellRows <= 2 * Flight3DLimits.terrainHalfRows
            && cellCols >= 0 && cellCols <= 2 * Flight3DLimits.terrainMaxHalfCols
            && cellEastM > 0 && cellNorthM > 0 && westX.isFinite && northY.isFinite
            && rawM.count == cellRows * cellCols && cornerM.count == (cellRows + 1) * (cellCols + 1)
    }

    /// The four corner heights of a DRAWN cell: one that has data and four finite corners. nil for every other
    /// cell. `heightM`, `extremesM` and the mesh builder all ask here, so they agree on which cells exist.
    fileprivate func cellCorners(row: Int, col: Int) -> (nw: Float, ne: Float, sw: Float, se: Float)? {
        guard isWellFormed, row >= 0, row < cellRows, col >= 0, col < cellCols,
              rawM[row * cellCols + col].isFinite else { return nil }
        let north = row * (cellCols + 1) + col, south = north + cellCols + 1
        assert(south + 1 < cornerM.count, "a cell inside the block has its four corners in the array")
        let corners = (nw: cornerM[north], ne: cornerM[north + 1], sw: cornerM[south], se: cornerM[south + 1])
        guard corners.nw.isFinite, corners.ne.isFinite, corners.sw.isFinite, corners.se.isFinite else { return nil }
        assert(min(min(corners.nw, corners.ne), min(corners.sw, corners.se)) >= rawM[row * cellCols + col],
               "corner-max: no corner of a cell is below the cell's own value")
        return corners
    }

    /// The cell under a world point and the point's place inside it: `u` the fraction east of the cell's west
    /// edge, `v` the fraction south of its north edge. A point on a line between two cells belongs to the cell
    /// south or east of the line (the floor rule of the app's lookup); a point on the block's own south or
    /// east edge belongs to the last row or column. nil off the block.
    private func locate(x: Double, y: Double) -> (row: Int, col: Int, u: Double, v: Double)? {
        guard isWellFormed, cellRows > 0, cellCols > 0, x.isFinite, y.isFinite else { return nil }
        let east = (x - westX) / cellEastM, south = (northY - y) / cellNorthM
        guard east >= 0, south >= 0, east <= Double(cellCols), south <= Double(cellRows) else { return nil }
        let col = min(Int(east), cellCols - 1), row = min(Int(south), cellRows - 1)
        let u = east - Double(col), v = south - Double(row)
        assert(row >= 0 && col >= 0, "a point inside the block is in one of its cells")
        assert(u >= 0 && u <= 1 && v >= 0 && v <= 1, "and its place inside that cell is a fraction")
        return (row, col, u, v)
    }

    /// Widens `found` by one cell, if that cell is drawn.
    private func include(row: Int, col: Int, into found: inout (lowestM: Double, highestM: Double)) {
        guard let corners = cellCorners(row: row, col: col) else { return }
        found.lowestM = min(found.lowestM, Double(rawM[row * cellCols + col]))
        found.highestM = max(found.highestM, Double(max(max(corners.nw, corners.ne), max(corners.sw, corners.se))))
    }

    /// The cells along one axis that a box reaching from `from` to `to` (measured in cells from the block's
    /// edge) can touch. Empty when the box misses the block.
    private static func cellSpan(from: Double, to: Double, count: Int) -> Range<Int> {
        assert(from <= to, "a box runs from its low side to its high side")
        guard count > 0, to >= 0, from < Double(count) else { return 0 ..< 0 }
        let first = Int(max(from, 0)), last = Int(min(to, Double(count - 1)))
        assert(first >= 0 && last < count, "the span stays inside the block")
        return first <= last ? first ..< last + 1 : 0 ..< 0
    }

    private static func kept(_ height: Double, within a: Double, _ b: Double, _ c: Double) -> Double {
        min(max(height, min(a, min(b, c))), max(a, max(b, c)))
    }
}

enum Flight3DTerrainBuilder {
    /// Hillshade: `ambient + diffuse x (n . L) / L.z`, clamped. Flat ground is exactly 1 (the tint unchanged);
    /// a slope facing the light may go a fifth brighter, one facing away never under 0.30, so a shaded valley
    /// keeps its tint and stays readable.
    private static let shadeAmbient = 0.45
    private static let shadeDiffuse = 0.55
    private static let shadeMin = 0.30
    private static let shadeMax = 1.20
    /// Toward the light: from the north-west and above, the convention of printed relief maps. Unit length.
    private static let lightDirection = F3Vec3(x: -0.5, y: 0.5, z: 0.7071)
    private static let verticesPerCell = 4
    /// Corners of a cell in vertex order: NW 0, NE 1, SW 2, SE 3. Both splits are counter-clockwise from above.
    private static let indicesNWSE: [UInt32] = [0, 2, 3, 0, 3, 1]
    private static let indicesNESW: [UInt32] = [0, 2, 1, 1, 2, 3]

    /// The drawn surface for a plan, from the cells a window holds for it.
    ///
    /// The plan says where the lattice is; the window only supplies cell values by global index, and the cell
    /// size. Cells the window does not hold are no data. A plan larger than the terrain caps is asserted and
    /// cut down to them. A window whose grid description cannot be a lattice is asserted and treated as empty
    /// (`hasAnyData` false: the caller shows the "no terrain" chip and draws everything else).
    static func surface(window: Flight3DTerrainWindow, plan: Flight3DTerrainPlan) -> Flight3DTerrainSurface {
        let halfRows = min(max(plan.halfRows, 0), Flight3DLimits.terrainHalfRows)
        let halfCols = min(max(plan.halfCols, 0), Flight3DLimits.terrainMaxHalfCols)
        assert(halfRows == plan.halfRows && halfCols == plan.halfCols, "a plan beyond the caps would overflow the terrain buffers")
        let usable = Flight3DTerrainLattice.isUsable(latMaxDeg: window.latMaxDeg, lonMinDeg: window.lonMinDeg,
                                                    cellsPerDegree: window.cellsPerDegree)
        assert(usable, "the window must carry the grid header's own values")
        let cpd = usable ? window.cellsPerDegree : Flight3DTerrainLattice.standInCellsPerDegree
        let frame = Flight3DLocalFrame(anchor: plan.anchor)
        let cellEastM = frame.metersPerDegreeLon / cpd, cellNorthM = Flight3DGeo.metersPerDegreeLat / cpd
        let rows = 2 * halfRows, cols = 2 * halfCols

        let padded = paddedCells(window: usable ? window : nil, rows: rows, cols: cols,
                                 firstRow: Flight3DTerrainLattice.bounded(plan.cornerRow) - halfRows,
                                 firstCol: Flight3DTerrainLattice.bounded(plan.cornerCol) - halfCols)
        let corners = cornerMaxima(padded: padded, rows: rows, cols: cols)
        let apron = Flight3DTerrainLattice.apronCells
        var raw = [Float](repeating: .nan, count: rows * cols)
        for row in 0 ..< rows {
            for col in 0 ..< cols { raw[row * cols + col] = padded[(row + apron) * (cols + 2 * apron) + col + apron] }
        }
        let summary = blockExtremes(raw: raw, corners: corners, rows: rows, cols: cols)
        return Flight3DTerrainSurface(
            frame: frame, cellRows: rows, cellCols: cols, westX: -Double(halfCols) * cellEastM,
            northY: Double(halfRows) * cellNorthM, cellEastM: cellEastM, cellNorthM: cellNorthM, cornerM: corners,
            rawM: raw, lowestM: summary.lowestM, highestM: summary.highestM, hasAnyData: summary.dataCells > 0,
            hasMissingData: summary.dataCells < rows * cols)
    }

    /// Four vertices and two triangles (counter-clockwise seen from above) per cell with four finite corners.
    /// rgb = tint(corner height) x hillshade(corner), a = 1, aux = the cell's RAW value on all four vertices.
    ///
    /// "Per cell with four finite corners" means per DRAWN cell: one that has data (see the surface). Vertices
    /// are not shared between cells because `aux` differs from cell to cell; position and colour depend on the
    /// corner alone, so neighbours still meet without a crack or a colour step. Positions are narrowed to Float
    /// here and nowhere earlier. A surface whose arrays do not match its counts is asserted and gives `.empty`.
    static func mesh(_ surface: Flight3DTerrainSurface, palette: Flight3DPalette) -> Flight3DMesh {
        assert(surface.isWellFormed, "a surface comes from Flight3DTerrainBuilder.surface")
        guard surface.isWellFormed else { return .empty }
        let colors = cornerColors(surface, palette: palette)
        var drawn = 0
        for value in surface.rawM where value.isFinite { drawn += 1 }
        var mesh = Flight3DMesh(vertices: [], indices: [])
        mesh.vertices.reserveCapacity(drawn * verticesPerCell * Flight3DLimits.vertexFloats)
        mesh.indices.reserveCapacity(drawn * indicesNWSE.count)
        for row in 0 ..< surface.cellRows {
            for col in 0 ..< surface.cellCols where surface.cellCorners(row: row, col: col) != nil {
                let base = UInt32(mesh.vertexCount)
                let aux = surface.rawM[row * surface.cellCols + col]
                appendVertex(surface, cornerRow: row, cornerCol: col, aux: aux, colors: colors, to: &mesh)
                appendVertex(surface, cornerRow: row, cornerCol: col + 1, aux: aux, colors: colors, to: &mesh)
                appendVertex(surface, cornerRow: row + 1, cornerCol: col, aux: aux, colors: colors, to: &mesh)
                appendVertex(surface, cornerRow: row + 1, cornerCol: col + 1, aux: aux, colors: colors, to: &mesh)
                for offset in surface.splitsNWSE(row: row, col: col) ? indicesNWSE : indicesNESW {
                    mesh.indices.append(base + offset)
                }
            }
        }
        assert(mesh.vertexCount <= Flight3DLimits.maxTerrainVertices && mesh.indices.count <= Flight3DLimits.maxTerrainIndices,
               "the terrain mesh fits the buffers sized from the caps")
        assert(mesh.vertexCount * indicesNWSE.count == mesh.indices.count * verticesPerCell, "four vertices and six indices a cell")
        return mesh
    }

    // MARK: Surface

    /// The block's cells with the apron round them, row-major, NaN where the window has no value (a nil
    /// window has none at all). `firstRow`, `firstCol`: global indices of the block's north-west cell.
    private static func paddedCells(window: Flight3DTerrainWindow?, rows: Int, cols: Int,
                                    firstRow: Int, firstCol: Int) -> [Float] {
        assert(rows >= 0 && cols >= 0, "the block has a size")
        let apron = Flight3DTerrainLattice.apronCells
        let height = rows + 2 * apron, width = cols + 2 * apron
        var padded = [Float](repeating: .nan, count: height * width)
        guard let window else { return padded }
        for row in 0 ..< height {
            for col in 0 ..< width {
                if let cellM = window.cellM(row: firstRow - apron + row, col: firstCol - apron + col) {
                    padded[row * width + col] = Float(cellM)
                }
            }
        }
        assert(padded.count == height * width, "one value per cell of the read block")
        return padded
    }

    /// Corner (i, j) is the maximum of the up to four cells that touch it and have data; NaN when none has.
    /// `Float.maximum` ignores a NaN operand, which is exactly "of those that have data".
    private static func cornerMaxima(padded: [Float], rows: Int, cols: Int) -> [Float] {
        let apron = Flight3DTerrainLattice.apronCells
        let width = cols + 2 * apron
        assert(apron >= 1 && padded.count == (rows + 2 * apron) * width, "the padded block carries the apron")
        var corners = [Float](repeating: .nan, count: (rows + 1) * (cols + 1))
        for i in 0 ... rows {
            for j in 0 ... cols {
                // The cell north-west of corner (i, j) is local (i - 1, j - 1); the other three follow it.
                let north = (i - 1 + apron) * width + j - 1 + apron, south = north + width
                corners[i * (cols + 1) + j] = Float.maximum(Float.maximum(padded[north], padded[north + 1]),
                                                            Float.maximum(padded[south], padded[south + 1]))
            }
        }
        assert(corners.count == (rows + 1) * (cols + 1), "one more corner than cells along each axis")
        return corners
    }

    /// The lowest raw value and the highest drawn corner over the cells with data (0 and 0 when there are
    /// none), and how many such cells there are.
    private static func blockExtremes(raw: [Float], corners: [Float], rows: Int, cols: Int)
        -> (lowestM: Double, highestM: Double, dataCells: Int) {
        assert(raw.count == rows * cols && corners.count == (rows + 1) * (cols + 1), "arrays sized for the block")
        var lowest = Float.infinity, highest = -Float.infinity, dataCells = 0
        for row in 0 ..< rows {
            for col in 0 ..< cols where raw[row * cols + col].isFinite {
                let north = row * (cols + 1) + col, south = north + cols + 1
                dataCells += 1
                lowest = min(lowest, raw[row * cols + col])
                highest = max(highest, max(max(corners[north], corners[north + 1]), max(corners[south], corners[south + 1])))
            }
        }
        guard dataCells > 0 else { return (0, 0, 0) }
        assert(lowest <= highest, "a corner is never below a cell it touches")
        return (Double(lowest), Double(highest), dataCells)
    }

    // MARK: Mesh

    private static func appendVertex(_ surface: Flight3DTerrainSurface, cornerRow: Int, cornerCol: Int, aux: Float,
                                     colors: [Float], to mesh: inout Flight3DMesh) {
        let corner = cornerRow * (surface.cellCols + 1) + cornerCol
        assert(corner >= 0 && corner < surface.cornerM.count && 3 * corner + 2 < colors.count, "the corner exists")
        assert(surface.cornerM[corner].isFinite && aux.isFinite, "a drawn cell has finite corners and a raw value")
        mesh.vertices.append(Float(surface.westX + Double(cornerCol) * surface.cellEastM))
        mesh.vertices.append(Float(surface.northY - Double(cornerRow) * surface.cellNorthM))
        mesh.vertices.append(surface.cornerM[corner])
        mesh.vertices.append(colors[3 * corner])
        mesh.vertices.append(colors[3 * corner + 1])
        mesh.vertices.append(colors[3 * corner + 2])
        mesh.vertices.append(1)
        mesh.vertices.append(aux)
    }

    /// r, g, b for every corner (zeros where the corner has no data and is never drawn). The colour is a
    /// function of the corner alone, so the up to four cells that share a corner agree on it.
    private static func cornerColors(_ surface: Flight3DTerrainSurface, palette: Flight3DPalette) -> [Float] {
        let rows = surface.cellRows, cols = surface.cellCols, stride = cols + 1
        assert(surface.cornerM.count == (rows + 1) * stride, "one height per corner")
        var colors = [Float](repeating: 0, count: surface.cornerM.count * 3)
        for i in 0 ... rows {
            for j in 0 ... cols where surface.cornerM[i * stride + j].isFinite {
                let here = surface.cornerM[i * stride + j]
                let west = j > 0 ? surface.cornerM[i * stride + j - 1] : Float.nan
                let east = j < cols ? surface.cornerM[i * stride + j + 1] : Float.nan
                let north = i > 0 ? surface.cornerM[(i - 1) * stride + j] : Float.nan
                let south = i < rows ? surface.cornerM[(i + 1) * stride + j] : Float.nan
                let gx = slope(from: west, through: here, to: east, spacingM: surface.cellEastM)
                let gy = slope(from: south, through: here, to: north, spacingM: surface.cellNorthM)
                let color = palette.terrainTint(heightM: Double(here)).scaled(Float(shade(gx: gx, gy: gy)))
                colors[3 * (i * stride + j)] = color.r
                colors[3 * (i * stride + j) + 1] = color.g
                colors[3 * (i * stride + j) + 2] = color.b
            }
        }
        assert(colors.count == surface.cornerM.count * 3, "three channels per corner")
        return colors
    }

    /// Rise per metre along one axis at a corner: the central difference when both neighbours have data,
    /// one-sided when one has (the block's edge, the edge of the data), level when neither has.
    private static func slope(from low: Float, through here: Float, to high: Float, spacingM: Double) -> Double {
        assert(here.isFinite && spacingM > 0, "a slope is taken at a corner with data")
        let slope: Double
        switch (low.isFinite, high.isFinite) {
        case (true, true): slope = Double(high - low) / (2 * spacingM)
        case (false, true): slope = Double(high - here) / spacingM
        case (true, false): slope = Double(here - low) / spacingM
        case (false, false): slope = 0
        }
        assert(slope.isFinite, "a slope between heights with data is a number")
        return slope
    }

    /// The brightness of a corner whose surface rises `gx` metres per metre east and `gy` per metre north.
    ///
    /// ⚠️ The gain steepens the NORMAL only. It must never reach a vertex position: the geometry is the data.
    private static func shade(gx: Double, gy: Double) -> Double {
        assert(gx.isFinite && gy.isFinite, "a slope between finite heights is finite")
        let gain = Flight3DLimits.hillshadeHorizontalGain
        let normal = F3Vec3(x: -gain * gx, y: -gain * gy, z: 1)
        let lit = normal.dot(lightDirection) / normal.length / lightDirection.z
        let shade = min(max(shadeAmbient + shadeDiffuse * lit, shadeMin), shadeMax)
        assert(shade >= shadeMin && shade <= shadeMax, "the shade stays inside its clamps")
        return shade
    }
}

struct Flight3DAwarenessInput: Equatable, Sendable {
    var altitudeMSLm: Double                         // AGLReading.altitudeMSLm
    var marginM: Double                              // AGLReading.marginFt in metres (accuracy + 80 m)
    var terrainUnderM: Double                        // AGLReading.terrainElevationM
}

enum Flight3DAwarenessOff: Int, Sendable {
    case onGround, belowModel, noAccuracy, noAltitude, altitudeUntrusted, sourcesDisagree, noTerrain
}

enum Flight3DAwarenessState: Equatable, Sendable {
    case on(cautionAtOrAboveM: Double, warningAtOrAboveM: Double, lowNote: Bool)
    case off(Flight3DAwarenessOff)
}

/// Whether terrain cells are coloured against the aircraft's altitude, and at which cell heights.
///
/// ⚠️ The thresholds come from the AGL reading ALONE: its altitude and its own margin, which is that fix's
/// stated accuracy plus the grid's allowance. The altitude the aircraft is drawn at can come from another
/// receiver and is used only to check that the two agree. No accuracy is ever assumed: without a reading the
/// colouring is off, and every off state carries the reason the screen prints.
enum Flight3DAwareness {
    /// Thresholds are raw-cell heights: warning = altitude - margin - warningClearanceM, caution = altitude -
    /// margin - cautionClearanceM, both from `input` alone. Order of the off tests: noTerrain, input nil
    /// (-> `missing`), |drawnAltitudeM - input.altitudeMSLm| > awarenessAgreementM (sourcesDisagree), onGround,
    /// belowModel. lowNote when altitudeMSLm - terrainUnderM - marginM < lowNoteBelowConservativeAglM (all metres).
    ///
    /// Two cases the list leaves open are both answered "off". A reading there is, but no altitude the
    /// aircraft is drawn at: `noAltitude`, tested where the agreement test is, because a picture that does not
    /// know where to put the aircraft has nothing to agree with. A reading whose numbers are not numbers, or
    /// whose margin is negative: asserted, and `altitudeUntrusted`.
    static func evaluate(input: Flight3DAwarenessInput?, missing: Flight3DAwarenessOff, drawnAltitudeM: Double?,
                         onGround: Bool, belowModel: Bool, hasTerrain: Bool) -> Flight3DAwarenessState {
        guard hasTerrain else { return .off(.noTerrain) }
        guard let input else { return .off(missing) }
        let usable = input.altitudeMSLm.isFinite && input.terrainUnderM.isFinite && input.marginM.isFinite && input.marginM >= 0
        assert(usable, "an AGL reading carries finite metres and a margin that is not negative")
        guard usable else { return .off(.altitudeUntrusted) }
        guard let drawn = drawnAltitudeM, drawn.isFinite else { return .off(.noAltitude) }
        guard abs(drawn - input.altitudeMSLm) <= Flight3DLimits.awarenessAgreementM else { return .off(.sourcesDisagree) }
        if onGround { return .off(.onGround) }
        if belowModel { return .off(.belowModel) }

        let warning = input.altitudeMSLm - input.marginM - Flight3DLimits.warningClearanceM
        let caution = input.altitudeMSLm - input.marginM - Flight3DLimits.cautionClearanceM
        let conservativeAglM = input.altitudeMSLm - input.terrainUnderM - input.marginM
        assert(caution < warning, "caution starts lower than warning, so a cell is never both")
        return .on(cautionAtOrAboveM: caution, warningAtOrAboveM: warning,
                   lowNote: conservativeAglM < Flight3DLimits.lowNoteBelowConservativeAglM)
    }
}
