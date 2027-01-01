import XCTest
@testable import ATCTranscribe

/// The footprint of an airspace volume: a ring tidied, its holes cut in, and the whole filled with triangles.
///
/// A fill that is wrong does not look wrong. A triangle laid across a notch, or over a hole, is the same
/// faint colour as the rest and says "this airspace is here" where it is not. So these tests do not stop at
/// "some triangles came back": every fill is checked to add up to the ring's area AND to cover exactly the
/// ring, by asking of sample points how many triangles hold them (one inside, none outside or in a hole).
///
/// `testRealAirspaceCounts` runs every ring of the bundled table and pins what it finds. The numbers are
/// facts about today's `airspace.json`; when a data cycle moves them, update the pins with the measured
/// values in the same commit as the data.
final class Flight3DPolygonTests: XCTestCase {

    // MARK: Helpers

    private func pt(_ x: Double, _ y: Double) -> F3Point2 { F3Point2(x: x, y: y) }

    private func rectangle(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> [F3Point2] {
        [pt(x0, y0), pt(x1, y0), pt(x1, y1), pt(x0, y1)]
    }

    /// The same ring starting `start` corners later.
    private func turned(_ ring: [F3Point2], by start: Int) -> [F3Point2] {
        Array(ring[start...]) + Array(ring[..<start])
    }

    private func turn(_ a: F3Point2, _ b: F3Point2, _ c: F3Point2) -> Double {
        (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    }

    /// How far `q` is to the left of the line from `a` to `b`, metres (negative: to the right).
    private func leftOf(_ a: F3Point2, _ b: F3Point2, _ q: F3Point2) -> Double {
        let length = ((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)).squareRoot()
        return turn(a, b, q) / max(length, 1e-12)
    }

    private func distance(_ a: F3Point2, _ b: F3Point2) -> Double {
        ((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)).squareRoot()
    }

    /// The distance from `q` to the segment a-b, metres.
    private func distance(_ q: F3Point2, toSegment a: F3Point2, _ b: F3Point2) -> Double {
        let abX = b.x - a.x, abY = b.y - a.y
        let lengthSquared = abX * abX + abY * abY
        let t = lengthSquared > 0 ? min(max(((q.x - a.x) * abX + (q.y - a.y) * abY) / lengthSquared, 0), 1) : 0
        let dx = q.x - (a.x + t * abX), dy = q.y - (a.y + t * abY)
        return (dx * dx + dy * dy).squareRoot()
    }

    /// The signed areas of the triangles, in order. Empty when the index list is not whole triples in range.
    private func triangleAreasM2(_ triangles: [Int], of polygon: [F3Point2]) -> [Double] {
        guard triangles.count % 3 == 0, triangles.allSatisfy({ $0 >= 0 && $0 < polygon.count }) else { return [] }
        return stride(from: 0, to: triangles.count, by: 3).map { k in
            turn(polygon[triangles[k]], polygon[triangles[k + 1]], polygon[triangles[k + 2]]) / 2
        }
    }

    /// The area a fill of `outer` less `holes` must have, by shoelace: what the airspace builder passes.
    private func areaM2(of outer: [F3Point2], less holes: [[F3Point2]] = []) -> Double {
        var area = abs(Flight3DPolygon.signedAreaM2(outer))
        for hole in holes { area -= abs(Flight3DPolygon.signedAreaM2(hole)) }
        return area
    }

    /// How many triangles hold `q` strictly inside. nil when `q` is within `marginM` of an edge of a
    /// triangle it is in or beside: there the count depends on rounding and proves nothing.
    private func cover(of q: F3Point2, by triangles: [Int], of polygon: [F3Point2], marginM: Double) -> Int? {
        var count = 0
        for k in stride(from: 0, to: triangles.count, by: 3) {
            let a = polygon[triangles[k]], b = polygon[triangles[k + 1]], c = polygon[triangles[k + 2]]
            let nearest = min(leftOf(a, b, q), leftOf(b, c, q), leftOf(c, a, q))
            if nearest > marginM { count += 1 } else if nearest >= -marginM { return nil }
        }
        return count
    }

    /// Asserts that `triangles` fill `outer` less `holes` exactly: whole counter-clockwise triples that add
    /// up to the area, and `samples` random points of the bounding box each held by one triangle when inside
    /// the shape and by none when outside it or in a hole. Returns how many points could be judged.
    @discardableResult
    private func assertFills(_ triangles: [Int]?, polygon: [F3Point2], outer: [F3Point2], holes: [[F3Point2]] = [],
                             samples: Int = 400, seed: UInt64 = 1, _ what: String = "",
                             file: StaticString = #filePath, line: UInt = #line) -> Int {
        guard let triangles else {
            XCTFail("no fill \(what)", file: file, line: line)
            return 0
        }
        let areas = triangleAreasM2(triangles, of: polygon)
        XCTAssertEqual(areas.count * 3, triangles.count, "whole triples of valid indices \(what)", file: file, line: line)
        XCTAssertFalse(areas.isEmpty, "at least one triangle \(what)", file: file, line: line)
        XCTAssertTrue(areas.allSatisfy { $0 > 0 }, "every triangle is counter-clockwise \(what)", file: file, line: line)
        let expected = areaM2(of: outer, less: holes)
        XCTAssertEqual(areas.reduce(0, +), expected, accuracy: expected * 1e-9, "the triangles add up to the area \(what)",
                       file: file, line: line)
        guard let minX = outer.map(\.x).min(), let maxX = outer.map(\.x).max(),
              let minY = outer.map(\.y).min(), let maxY = outer.map(\.y).max(), !areas.isEmpty else { return 0 }
        let marginM = max(maxX - minX, maxY - minY) * 1e-7
        var random = SplitMix64(state: seed)
        var judged = 0
        for _ in 0 ..< samples {
            let q = pt(Double.random(in: minX ... maxX, using: &random), Double.random(in: minY ... maxY, using: &random))
            guard let held = cover(of: q, by: triangles, of: polygon, marginM: marginM) else { continue }
            let inside = Flight3DPolygon.contains(q, ring: outer) && !holes.contains { Flight3DPolygon.contains(q, ring: $0) }
            XCTAssertEqual(held, inside ? 1 : 0, "point (\(q.x), \(q.y)) \(what)", file: file, line: line)
            judged += 1
        }
        return judged
    }

    /// True when a vertex of `polygon` lies on the boundary of one of the triangles without being one of its
    /// corners (by position): the T-junction an ear cut through a vertex leaves behind.
    private func hasVertexOnATriangleEdge(_ triangles: [Int], of polygon: [F3Point2]) -> Bool {
        for k in stride(from: 0, to: triangles.count, by: 3) {
            let a = polygon[triangles[k]], b = polygon[triangles[k + 1]], c = polygon[triangles[k + 2]]
            for v in polygon where v != a && v != b && v != c {
                let sides = [turn(a, b, v), turn(b, c, v), turn(c, a, v)]
                if sides.allSatisfy({ $0 >= 0 }) && sides.contains(0) { return true }
            }
        }
        return false
    }

    private func triples(_ triangles: [Int]) -> [Set<Int>] {
        stride(from: 0, to: triangles.count - triangles.count % 3, by: 3).map { Set(triangles[$0 ..< $0 + 3]) }
    }

    /// A ring that is simple by construction: `count` corners at strictly increasing angles round `centre`,
    /// each at its own radius. With `grid`, every corner is moved to the nearest grid point, which puts
    /// corners exactly in line with one another; the callers keep the radii large enough against the grid
    /// that the angles stay in order.
    private func starRing(count: Int, centre: F3Point2, radius: ClosedRange<Double>, grid: Double?,
                          random: inout SplitMix64) -> [F3Point2] {
        (0 ..< count).map { k in
            let angle = (Double(k) + Double.random(in: 0.25 ... 0.75, using: &random)) / Double(count) * 2 * Double.pi
            let r = Double.random(in: radius, using: &random)
            let x = centre.x + r * cos(angle), y = centre.y + r * sin(angle)
            guard let grid else { return pt(x, y) }
            return pt((x / grid).rounded() * grid, (y / grid).rounded() * grid)
        }
    }

    /// A fixed sequence, so a failure names the same point on every machine.
    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // MARK: Area and containment

    func testSignedAreaSign() {
        let ccw = rectangle(0, 0, 4, 3)
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(ccw), 12, "east, then north, then west: counter-clockwise is positive")
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(Array(ccw.reversed())), -12)
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(ccw + [ccw[0]]), 12, "a closing duplicate adds nothing")
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(turned(ccw, by: 2)), 12, "nor does the starting corner matter")

        let far = ccw.map { pt($0.x + 150_000.3, $0.y - 90_000.7) }
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(far), 12, accuracy: 1e-6, "a small ring far from the anchor keeps its area")

        XCTAssertEqual(Flight3DPolygon.signedAreaM2([]), 0)
        XCTAssertEqual(Flight3DPolygon.signedAreaM2([pt(0, 0), pt(5, 5)]), 0, "two points enclose nothing")
        XCTAssertEqual(Flight3DPolygon.signedAreaM2([pt(0, 0), pt(5, 5), pt(9, 9)]), 0, "nor do three in a line")

        // The sign convention is the local frame's: a ring walked SW, SE, NE, NW on the map is counter-clockwise.
        let frame = Flight3DLocalFrame(anchor: F3Coord(latDeg: 40, lonDeg: -105))
        let corners = [F3Coord(latDeg: 40, lonDeg: -105), F3Coord(latDeg: 40, lonDeg: -104.9),
                       F3Coord(latDeg: 40.1, lonDeg: -104.9), F3Coord(latDeg: 40.1, lonDeg: -105)]
        let local = corners.map { c -> F3Point2 in
            let w = frame.world(c, altitudeM: 0)
            return pt(w.x, w.y)
        }
        XCTAssertGreaterThan(Flight3DPolygon.signedAreaM2(local), 0)
        let tenthEachWayM2: Double = 0.01 * frame.metersPerDegreeLon * Flight3DGeo.metersPerDegreeLat
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(local), tenthEachWayM2, accuracy: 1, "in the frame's own scale")
    }

    func testContainsCountsBoundaryAsInside() {
        let lShape = [pt(0, 0), pt(4, 0), pt(4, 2), pt(2, 2), pt(2, 4), pt(0, 4)]
        let sameRing: [[F3Point2]] = [lShape, Array(lShape.reversed()), lShape + [lShape[0]]]
        for ring in sameRing {
            XCTAssertTrue(Flight3DPolygon.contains(pt(1, 1), ring: ring))
            XCTAssertTrue(Flight3DPolygon.contains(pt(1, 3), ring: ring))
            XCTAssertFalse(Flight3DPolygon.contains(pt(3, 3), ring: ring), "the notch of the L is outside")
            XCTAssertFalse(Flight3DPolygon.contains(pt(-0.001, 1), ring: ring))
            XCTAssertFalse(Flight3DPolygon.contains(pt(5, 2), ring: ring), "level with a vertex and beyond it")
            XCTAssertTrue(Flight3DPolygon.contains(pt(4, 1), ring: ring), "a point on an edge is under the airspace")
            XCTAssertTrue(Flight3DPolygon.contains(pt(2, 3), ring: ring), "also on an inner edge")
            XCTAssertTrue(Flight3DPolygon.contains(pt(2, 2), ring: ring), "and on a vertex")
            XCTAssertTrue(Flight3DPolygon.contains(pt(1, 2), ring: ring), "a ray that passes through a vertex still counts once")
        }
        XCTAssertFalse(Flight3DPolygon.contains(pt(0, 0), ring: [pt(0, 0), pt(1, 1)]), "two points contain nothing")
    }

    // MARK: Cleaning

    func testCleanedDropsDuplicatesAndSpikes() {
        let a = pt(0, 0), b = pt(100, 0), c = pt(100, 100), d = pt(0, 100)
        let square = [a, b, c, d]

        XCTAssertEqual(Flight3DPolygon.cleaned(square), square, "a clean ring comes back as it is")
        XCTAssertEqual(Flight3DPolygon.cleaned(square + [a]), square, "the closing duplicate goes")
        XCTAssertEqual(Flight3DPolygon.cleaned(Array(square.reversed())), Array(square.reversed()), "the winding is kept")

        let repeats = [a, pt(0.5, 0.2), b, pt(100.3, 0.3), b, c, c, d, pt(0.2, 99.9), pt(0.4, 0.4)]
        XCTAssertEqual(Flight3DPolygon.cleaned(repeats), square, "points within 1 m of the one kept before them go")
        XCTAssertEqual(Flight3DPolygon.cleaned([a, pt(1.5, 0), b, c, d]), square, "so does a point on a straight run")
        XCTAssertEqual(Flight3DPolygon.cleaned([a, pt(25, 0), pt(50, 0), pt(75, 0), b, c, d]), square)
        XCTAssertEqual(Flight3DPolygon.cleaned([a, b, pt(100, 1.5), c, d]), square)

        let tip = pt(100, -500)
        XCTAssertEqual(Flight3DPolygon.cleaned([a, b, tip, b, c, d]), square, "a spike that goes out and back along itself")
        XCTAssertEqual(Flight3DPolygon.cleaned([a, b, pt(100, -5), pt(100.2, -0.3), c, d]), square, "or back to within a metre")
        XCTAssertEqual(Flight3DPolygon.cleaned([a, b, tip, pt(100, -200), c, d]), square, "or only part of the way back")
        XCTAssertEqual(Flight3DPolygon.cleaned([tip, b, c, d, a, b, tip]), [c, d, a, b], "a spike across the ring's own join")
        XCTAssertEqual(Flight3DPolygon.cleaned([pt(0, 50), a, b, c, d, pt(0, 50)]), square, "a straight run across the join")
        XCTAssertEqual(Flight3DPolygon.cleaned([pt(0.3, 0.3), b, c, d, a]), [pt(0.3, 0.3), b, c, d],
                       "a repeat across the join: the later of the two goes, as anywhere else")

        let sliver = [a, b, tip, pt(103, 0), c, d]
        XCTAssertEqual(Flight3DPolygon.cleaned(sliver), sliver, "a sliver WITH area is a shape, not a spike: it stays")

        XCTAssertNil(Flight3DPolygon.cleaned([a, b]), "below three points there is no ring")
        XCTAssertNil(Flight3DPolygon.cleaned([a, b, a]), "two points and their closing duplicate")
        XCTAssertNil(Flight3DPolygon.cleaned([a, b, pt(50, 0), a]), "three points in a line")
        XCTAssertNil(Flight3DPolygon.cleaned([a, pt(0.3, 0.3), pt(0.6, 0), pt(0.2, 0.5)]), "all within a metre")
        XCTAssertNil(Flight3DPolygon.cleaned([]))
    }

    /// A point is judged against the points kept before it. Judged against its neighbours in the input, a
    /// quarter circle sampled every 0.6 m would lose every point (each lies almost on the line between its
    /// neighbours) and come back as a triangle.
    func testCleanedThinsACurveWithoutStraighteningIt() {
        var arc: [F3Point2] = [pt(0, 0)]
        for step in 0 ... 130 {
            let angle = Double(step) / 130 * Double.pi / 2
            arc.append(pt(50 * cos(angle), 50 * sin(angle)))
        }
        guard let thinned = Flight3DPolygon.cleaned(arc) else { return XCTFail("the quarter circle is a ring") }
        XCTAssertLessThan(thinned.count, arc.count / 2, "the run is thinned")
        XCTAssertGreaterThan(thinned.count, 6, "but not to a triangle")
        XCTAssertTrue(thinned.allSatisfy { arc.contains($0) }, "only by dropping points, never by moving one")
        for p in arc {
            let gaps = thinned.indices.map { distance(p, toSegment: thinned[$0], thinned[($0 + 1) % thinned.count]) }
            XCTAssertLessThan(gaps.min() ?? .infinity, 1, "a dropped point is still within a metre of the outline")
        }
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(thinned), Flight3DPolygon.signedAreaM2(arc), accuracy: 60,
                       "1,963 m2 of quarter circle keeps its bulge")
        XCTAssertEqual(Flight3DPolygon.cleaned(thinned), thinned, "cleaning a cleaned ring changes nothing")
        for i in thinned.indices {
            XCTAssertGreaterThanOrEqual(distance(thinned[i], thinned[(i + 1) % thinned.count]), 1, "kept points are a metre apart")
        }
    }

    // MARK: Triangulation

    func testSquareAndConcaveL() {
        let square = rectangle(0, 0, 10, 10)
        let squareFill = Flight3DPolygon.triangulate(square, expectedAreaM2: 100)
        XCTAssertEqual(squareFill?.count, 6, "two triangles")
        assertFills(squareFill, polygon: square, outer: square, "(square)")

        let lShape = [pt(0, 0), pt(4, 0), pt(4, 2), pt(2, 2), pt(2, 4), pt(0, 4)]
        let lFill = Flight3DPolygon.triangulate(lShape, expectedAreaM2: 12)
        XCTAssertEqual(lFill?.count, 12, "n - 2 = four triangles")
        XCTAssertEqual(Set(lFill ?? []), Set(0 ..< 6), "every vertex is a corner of the fill")
        assertFills(lFill, polygon: lShape, outer: lShape, "(L)")
        XCTAssertFalse(hasVertexOnATriangleEdge(lFill ?? [], of: lShape))

        for start in 1 ..< lShape.count {
            let ring = turned(lShape, by: start)
            assertFills(Flight3DPolygon.triangulate(ring, expectedAreaM2: 12), polygon: ring, outer: ring,
                        "(L starting at vertex \(start))")
        }

        // A comb: the ear search has to pass many reflex corners and still fill every tooth and no slot.
        var comb: [F3Point2] = [pt(0, 0), pt(90, 0)]
        for tooth in stride(from: 8, through: 0, by: -1) {
            let x = Double(tooth) * 10
            comb += [pt(x + 10, 40), pt(x + 6, 40), pt(x + 6, 10), pt(x + 4, 10), pt(x + 4, 40), pt(x, 40)]
        }
        guard let cleanComb = Flight3DPolygon.cleaned(comb) else { return XCTFail("the comb is a ring") }
        XCTAssertEqual(cleanComb.count, 40, "the shared tooth corners and the straight runs between teeth are gone")
        let combM2 = Flight3DPolygon.signedAreaM2(cleanComb)
        let expectedCombM2: Double = 3_060           // a 90 x 40 block less nine slots of 2 x 30
        XCTAssertEqual(combM2, expectedCombM2, accuracy: 1e-9)
        let combFill = Flight3DPolygon.triangulate(cleanComb, expectedAreaM2: combM2)
        XCTAssertEqual(combFill?.count, 3 * (cleanComb.count - 2))
        assertFills(combFill, polygon: cleanComb, outer: cleanComb, samples: 2_000, "(comb)")

        XCTAssertNil(Flight3DPolygon.triangulate(Array(square.reversed()), expectedAreaM2: 100),
                     "a clockwise ring has no counter-clockwise ear: the caller passes merged(), which turns it")
        XCTAssertNil(Flight3DPolygon.triangulate(Array(lShape.reversed()), expectedAreaM2: 12))
        XCTAssertNil(Flight3DPolygon.triangulate([pt(0, 0), pt(1, 1)], expectedAreaM2: 1))
        XCTAssertEqual(Flight3DPolygon.triangulate([pt(0, 0), pt(2, 0), pt(0, 2)], expectedAreaM2: 2), [2, 0, 1],
                       "a triangle is its own fill")
    }

    func testRingWithHoleAreaIsOuterMinusHole() {
        let outer = rectangle(0, 0, 10, 10)
        let hole = rectangle(4, 4, 6, 6)

        // Every way round the two rings can arrive gives the same shape: outer counter-clockwise, hole clockwise.
        let windings: [(outer: [F3Point2], hole: [F3Point2])] = [
            (outer, hole), (Array(outer.reversed()), hole), (outer, Array(hole.reversed())),
            (Array(outer.reversed()), Array(hole.reversed())),
        ]
        for given in windings {
            guard let merged = Flight3DPolygon.merged(outer: given.outer, holes: [given.hole]) else {
                return XCTFail("the hole can be bridged")
            }
            XCTAssertEqual(merged.count, 10, "both rings, and the two ends of the bridge once more")
            XCTAssertEqual(Array(merged[0 ..< 3]), Array(outer[0 ..< 3]), "the outer ring counter-clockwise, as far as the bridge")
            XCTAssertEqual(Array(merged[3 ..< 8]), [pt(6, 6), pt(6, 4), pt(4, 4), pt(4, 6), pt(6, 6)],
                           "the hole clockwise from its east-most corner and back to it")
            XCTAssertEqual(Array(merged[8...]), [pt(10, 10), pt(0, 10)], "and on round the outer ring from where it left")
            XCTAssertEqual(Flight3DPolygon.signedAreaM2(merged), 96, accuracy: 1e-9, "outer minus hole; the bridge has no area")
            let fill = Flight3DPolygon.triangulate(merged, expectedAreaM2: 96)
            XCTAssertEqual(fill?.count, 3 * 8, "n + h triangles")
            assertFills(fill, polygon: merged, outer: outer, holes: [hole], samples: 1_000, "(square with a hole)")
            XCTAssertNil(Flight3DPolygon.triangulate(merged, expectedAreaM2: 100), "the hole is not filled in")
        }

        XCTAssertEqual(Flight3DPolygon.merged(outer: Array(outer.reversed()), holes: []), outer,
                       "with no hole the outer ring is only turned counter-clockwise")
        XCTAssertEqual(Flight3DPolygon.merged(outer: outer, holes: [[pt(4, 4), pt(6, 6)], [pt(3, 3), pt(5, 5), pt(7, 7)]]), outer,
                       "a hole without area cuts nothing")
        XCTAssertNil(Flight3DPolygon.merged(outer: outer, holes: [rectangle(20, 4, 22, 6)]), "a hole east of the ring")
        XCTAssertNil(Flight3DPolygon.merged(outer: outer, holes: [rectangle(-6, 4, -4, 6)]), "a hole west of the ring")
        XCTAssertNil(Flight3DPolygon.merged(outer: outer, holes: [rectangle(4, 4, 6, 16)]), "a hole that sticks out of the ring")
        XCTAssertNil(Flight3DPolygon.merged(outer: [pt(0, 0), pt(5, 5)], holes: []), "an outer ring of two points")
        XCTAssertNil(Flight3DPolygon.merged(outer: [pt(0, 0), pt(5, 5), pt(9, 9)], holes: []), "or of no area")
    }

    /// Two holes whose bridges meet at one vertex. The first bridge leaves that vertex twice in the ring, at
    /// the same place, and only one copy faces the second hole; joining to the other crosses the first bridge.
    func testSecondHoleBridgesToTheRightCopyOfABridgeEnd() {
        let outer = rectangle(0, 0, 20, 20)
        let east = [pt(14, 11), pt(15, 10), pt(16, 11), pt(15, 12)]
        let aboveTheBridge = [pt(13.5, 14), pt(14.5, 13), pt(15.5, 14), pt(14.5, 15)]
        let belowTheBridge = [pt(13.5, 8), pt(14.5, 7), pt(15.5, 8), pt(14.5, 9)]
        let cases: [[[F3Point2]]] = [[east, aboveTheBridge], [aboveTheBridge, east], [east, belowTheBridge], [belowTheBridge, east]]
        for holes in cases {
            guard let merged = Flight3DPolygon.merged(outer: outer, holes: holes) else { return XCTFail("both can be bridged") }
            XCTAssertEqual(merged.count, 16, "four corners, and each hole's four with its bridge's two ends again")
            XCTAssertEqual(merged.filter { $0 == pt(16, 11) }.count, 3, "both bridges end on the first hole's east corner")
            XCTAssertEqual(Flight3DPolygon.signedAreaM2(merged), 396, accuracy: 1e-9, "400 less two holes of 2 m2")
            let fill = Flight3DPolygon.triangulate(merged, expectedAreaM2: 396)
            XCTAssertEqual(fill?.count, 3 * (merged.count - 2))
            assertFills(fill, polygon: merged, outer: outer, holes: holes, samples: 4_000, "(two holes)")
        }

        // A row of holes on one line: each bridges to the one east of it, the last to the ring, and every
        // bridge lies on the line through all their corners.
        let row: [[F3Point2]] = stride(from: 2.0, to: 18.0, by: 4.0).map { x in
            [pt(x, 10), pt(x + 1, 9), pt(x + 2, 10), pt(x + 1, 11)]
        }
        guard let chained = Flight3DPolygon.merged(outer: outer, holes: row) else { return XCTFail("the row can be bridged") }
        let chainedFill = Flight3DPolygon.triangulate(chained, expectedAreaM2: 392)
        XCTAssertEqual(chainedFill?.count, 3 * (chained.count - 2))
        assertFills(chainedFill, polygon: chained, outer: outer, holes: row, samples: 4_000, "(a row of holes)")
    }

    /// Holes are joined east-most first and a bridge only runs east, so a bridge cannot pass THROUGH a hole
    /// that is still waiting. It can run along the side of one: two holes with the same east side and a
    /// corner of the ring in line with it. The hole whose side the bridge lay along would then find every
    /// way out of its own corner blocked, and the whole volume would lose its caps.
    func testBridgeDoesNotRunAlongTheSideOfAHole() {
        let lower = rectangle(4, 4, 6, 6), upper = rectangle(4, 8, 6, 10)
        // Which of a hole's two east corners its bridge leaves from is a tie, so the corner of the ring in
        // line with them is tried north of the holes and south of them.
        let cornerNorth = [pt(0, 0), pt(40, 0), pt(40, 14), pt(6, 30), pt(0, 14)]
        let cornerSouth = [pt(0, 0), pt(6, -16), pt(40, 0), pt(40, 14), pt(0, 14)]
        let rings: [(outer: [F3Point2], side: String)] = [(cornerNorth, "north"), (cornerSouth, "south")]
        let holeSets: [(holes: [[F3Point2]], order: String)] = [
            ([lower, upper], "lower then upper"), ([upper, lower], "upper then lower"), ([lower], "lower"), ([upper], "upper"),
        ]
        for (outer, side) in rings {
            for (holes, order) in holeSets {
                let what = "(\(order), ring corner to the \(side))"
                guard let merged = Flight3DPolygon.merged(outer: outer, holes: holes) else {
                    XCTFail("no bridge \(what)")
                    continue
                }
                XCTAssertEqual(merged.count, outer.count + 6 * holes.count)
                let fill = Flight3DPolygon.triangulate(merged, expectedAreaM2: areaM2(of: outer, less: holes))
                XCTAssertEqual(fill?.count, 3 * (merged.count - 2), "n - 2 triangles \(what)")
                assertFills(fill, polygon: merged, outer: outer, holes: holes, samples: 3_000, what)
            }
        }
    }

    /// Rings and holes that are valid by construction, so every one must be bridged and filled exactly.
    /// A third of them sit on a whole-metre grid, where corners line up with one another and with the
    /// bridges, which is where an in-triangle test shows what it does with a vertex ON an edge; the rest are
    /// tens of kilometres across and far from the anchor, as real airspace is.
    func testRandomRingsWithHolesFillExactly() {
        var random = SplitMix64(state: 2_024)
        var holesCut = 0, judged = 0
        for trial in 0 ..< 240 {
            let onGrid = trial % 3 == 0
            let grid: Double? = onGrid ? 1 : nil
            let unit = onGrid ? 1.0 : 250.0
            let centre = onGrid ? pt(0, 0) : pt(90_000, -140_000)
            let outer = starRing(count: Int.random(in: 8 ... 24, using: &random), centre: centre,
                                 radius: 40 * unit ... 80 * unit, grid: grid, random: &random)
            // The holes sit in the cells of a square well inside the ring's smallest radius, one to a cell.
            let perSide = Int.random(in: 1 ... 3, using: &random)
            let cell = 36 * unit / Double(perSide)
            var holes: [[F3Point2]] = []
            for cellIndex in 0 ..< perSide * perSide {
                let isCut = perSide == 1 || Bool.random(using: &random)
                guard isCut else { continue }
                let middle = pt(centre.x + (Double(cellIndex % perSide) + 0.5) * cell - 18 * unit,
                                centre.y + (Double(cellIndex / perSide) + 0.5) * cell - 18 * unit)
                let hole = starRing(count: Int.random(in: 4 ... 6, using: &random), centre: middle,
                                    radius: 4 * unit ... 0.4 * cell, grid: grid, random: &random)
                holes.append(Bool.random(using: &random) ? hole : Array(hole.reversed()))
            }
            let what = "(trial \(trial), \(holes.count) holes\(onGrid ? ", on the grid" : ""))"
            guard let cleanOuter = Flight3DPolygon.cleaned(outer) else { XCTFail("no outer ring \(what)"); continue }
            let cleanHoles = holes.compactMap { Flight3DPolygon.cleaned($0) }
            XCTAssertEqual(cleanHoles.count, holes.count, "every hole is a ring \(what)")
            guard let merged = Flight3DPolygon.merged(outer: cleanOuter, holes: cleanHoles) else {
                XCTFail("no bridge \(what)")
                continue
            }
            let fill = Flight3DPolygon.triangulate(merged, expectedAreaM2: areaM2(of: cleanOuter, less: cleanHoles))
            XCTAssertEqual(fill?.count, 3 * (merged.count - 2), "n - 2 triangles \(what)")
            judged += assertFills(fill, polygon: merged, outer: cleanOuter, holes: cleanHoles, samples: 300,
                                  seed: UInt64(trial), what)
            holesCut += cleanHoles.count
        }
        XCTAssertGreaterThan(holesCut, 500, "the shapes did have holes")
        XCTAssertGreaterThan(judged, 60_000, "and the cover check judged nearly all of its \(240 * 300) points")
    }

    /// The case the strict in-triangle test gets wrong. A square with a notch whose tip D sits exactly on
    /// both diagonals. Read strictly, D is "not inside" the ear at A, so the ear is cut with D on its far
    /// side; what is left touches itself at D, and the next ear (at B) then covers the notch.
    func testVertexOnEarEdgeBlocksEar() {
        let a = pt(0, 0), b = pt(4, 0), c = pt(4, 4), d = pt(2, 2), e = pt(0, 4)
        let notched = [a, b, c, d, e]
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(notched), 12, "the square less the notch C-D-E")

        let fill = Flight3DPolygon.triangulate(notched, expectedAreaM2: 12)
        XCTAssertEqual(fill?.count, 9, "three triangles")
        assertFills(fill, polygon: notched, outer: notched, samples: 2_000, "(notched square)")
        let cut = triples(fill ?? [])
        XCTAssertFalse(cut.contains([4, 0, 1]), "the ear at A has D on its far side E-B")
        XCTAssertFalse(cut.contains([0, 1, 2]), "the ear at B has D on its far side A-C")
        XCTAssertFalse(cut.contains([1, 2, 4]), "and E-B-C would cover the notch")
        XCTAssertTrue(cut.allSatisfy { $0.contains(3) }, "every triangle of the fill has D as a corner")
        XCTAssertFalse(hasVertexOnATriangleEdge(fill ?? [], of: notched), "no triangle edge runs through a vertex")

        for start in 1 ..< notched.count {
            let ring = turned(notched, by: start)
            let ringFill = Flight3DPolygon.triangulate(ring, expectedAreaM2: 12)
            assertFills(ringFill, polygon: ring, outer: ring, samples: 500, "(notch, starting at vertex \(start))")
            XCTAssertFalse(hasVertexOnATriangleEdge(ringFill ?? [], of: ring))
        }

        // The same on a plain edge: a vertex in the middle of a side blocks the ear that would span the side.
        let sided = [pt(0, 0), pt(2, 0), pt(4, 0), pt(4, 4), pt(0, 4)]
        let sidedFill = Flight3DPolygon.triangulate(sided, expectedAreaM2: 16)
        XCTAssertEqual(sidedFill?.count, 9)
        assertFills(sidedFill, polygon: sided, outer: sided, "(vertex on a side)")
        XCTAssertFalse(triples(sidedFill ?? []).contains([0, 2, 3]), "no triangle spans the side through its middle vertex")
        XCTAssertFalse(hasVertexOnATriangleEdge(sidedFill ?? [], of: sided))
    }

    func testBowTieReturnsNilWithinStepCap() {
        let even = [pt(0, 0), pt(2, 2), pt(2, 0), pt(0, 2)]
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(even), 0, "the two lobes cancel")
        XCTAssertNil(Flight3DPolygon.triangulate(even, expectedAreaM2: 2), "asked for the area of both lobes")
        XCTAssertNil(Flight3DPolygon.triangulate(Array(even.reversed()), expectedAreaM2: 2))
        XCTAssertNil(Flight3DPolygon.merged(outer: even, holes: []), "a ring of no area has no fill to bridge into")

        // Lobes of 4/3 and 16/3 m2: the shoelace area is their difference and an ear exists, so the search runs.
        let uneven = [pt(0, 0), pt(0, 2), pt(4, 0), pt(4, 4)]
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(uneven), 4, accuracy: 1e-12)
        let asked: [Double] = [4, 20.0 / 3, 16.0 / 3, 4.0 / 3]
        for expected in asked {
            XCTAssertNil(Flight3DPolygon.triangulate(uneven, expectedAreaM2: expected), "expected area \(expected)")
            XCTAssertNil(Flight3DPolygon.triangulate(Array(uneven.reversed()), expectedAreaM2: expected))
        }

        // The same figure at the largest size a ring may have: one lobe is wound the wrong way, so the
        // search runs out of ears part of the way round and must stop there.
        let n = Flight3DLimits.maxRingVertices - 1
        let eight = (0 ..< n).map { k -> F3Point2 in
            let t = (Double(k) + 0.25) / Double(n) * 2 * Double.pi
            return pt(5_000 * cos(t), 2_000 * sin(2 * t))
        }
        let lobeM2 = abs(Flight3DPolygon.signedAreaM2(eight.filter { $0.x > 0 }))
        XCTAssertGreaterThan(lobeM2, 10_000_000)
        XCTAssertLessThan(abs(Flight3DPolygon.signedAreaM2(eight)), lobeM2 / 100, "the lobes cancel")
        XCTAssertNil(Flight3DPolygon.triangulate(eight, expectedAreaM2: 2 * lobeM2))
        XCTAssertNil(Flight3DPolygon.triangulate(eight, expectedAreaM2: lobeM2))
        XCTAssertNil(Flight3DPolygon.triangulate(Array(eight.reversed()), expectedAreaM2: 2 * lobeM2))

        // Outlines that cross themselves as often as a ring of that size can. Whatever the answer, it comes
        // back (a search that did not stop would hang here), and a fill is only ever given when its
        // triangles add up to the area asked for.
        for skip in [2, 7, 100, 127] {
            let star = (0 ..< n).map { k -> F3Point2 in
                let angle = Double(k * skip) / Double(n) * 2 * Double.pi
                return pt(1_000 * cos(angle), 1_000 * sin(angle))
            }
            let shoelace = abs(Flight3DPolygon.signedAreaM2(star))
            XCTAssertGreaterThan(shoelace, 1)
            XCTAssertNil(Flight3DPolygon.triangulate(star, expectedAreaM2: shoelace / 2), "star, every \(skip)th point")
            if let fill = Flight3DPolygon.triangulate(star, expectedAreaM2: shoelace) {
                XCTAssertEqual(triangleAreasM2(fill, of: star).reduce(0, +), shoelace, accuracy: shoelace * 1e-6)
            }
        }
    }

    func testAreaGateRejectsWrongArea() {
        let lShape = [pt(0, 0), pt(4_000, 0), pt(4_000, 2_000), pt(2_000, 2_000), pt(2_000, 4_000), pt(0, 4_000)]
        let area = Flight3DPolygon.signedAreaM2(lShape)
        XCTAssertEqual(area, 12_000_000)
        XCTAssertEqual(Flight3DLimits.areaGateRelative, 1e-6)

        XCTAssertNotNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: area))
        XCTAssertNotNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: area * (1 + 5e-7)), "inside the gate")
        XCTAssertNotNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: area * (1 - 5e-7)))
        XCTAssertNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: area * (1 + 3e-6)), "three parts in a million too many")
        XCTAssertNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: area * (1 - 3e-6)))
        XCTAssertNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: 16_000_000), "the L is not its bounding square")
        XCTAssertNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: area / 2))

        XCTAssertNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: 0), "an area that is not positive is no area to check against")
        XCTAssertNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: -area))
        XCTAssertNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: .nan))
        XCTAssertNil(Flight3DPolygon.triangulate(lShape, expectedAreaM2: .infinity))

        // What the gate is for: a fill checked against an area it does not have. A ring with its hole cut
        // in is refused against the outer ring alone, and the outer ring alone against the area less the hole.
        let outer = rectangle(0, 0, 4_000, 4_000), hole = rectangle(1_000, 1_000, 2_000, 2_000)
        guard let cut = Flight3DPolygon.merged(outer: outer, holes: [hole]) else { return XCTFail("the hole can be bridged") }
        XCTAssertNotNil(Flight3DPolygon.triangulate(cut, expectedAreaM2: 15_000_000))
        XCTAssertNil(Flight3DPolygon.triangulate(cut, expectedAreaM2: 16_000_000))
        XCTAssertNil(Flight3DPolygon.triangulate(outer, expectedAreaM2: 15_000_000))
    }

    // MARK: Real data

    /// What one pass over the bundled airspace table found.
    private struct TableTally {
        var tooSmall: [String] = []
        var withHoles: [String] = []
        var filledRings = 0
        var cleanedPoints = 0
        var triangleCount = 0
        var largestCleaned = 0
        var largestMerged = 0
        var judged = 0
    }

    /// The rings of `volume` as the airspace builder sees them in a scene anchored `offset` degrees from the
    /// volume's first point: local metres, not yet cleaned.
    private func localRings(of volume: Flight3DVolumeInput, anchorOffset offset: F3Coord) -> [[F3Point2]] {
        guard let first = volume.rings.first?.first else { return [] }
        let frame = Flight3DLocalFrame(anchor: F3Coord(latDeg: first.latDeg + offset.latDeg, lonDeg: first.lonDeg + offset.lonDeg))
        return volume.rings.map { ring in
            ring.map { c -> F3Point2 in
                let w = frame.world(c, altitudeM: 0)
                return F3Point2(x: w.x, y: w.y)
            }
        }
    }

    /// Cleans every ring of `volume` and fills each on its own, as the builder does for a ring without
    /// holes. Returns the rings that had a shape worth drawing, in order (the outer ring first).
    private func fillEachRing(of volume: Flight3DVolumeInput, anchorOffset: F3Coord, seed: UInt64, _ what: String,
                              into tally: inout TableTally) -> [[F3Point2]] {
        var usable: [[F3Point2]] = []
        for local in localRings(of: volume, anchorOffset: anchorOffset) {
            guard let clean = Flight3DPolygon.cleaned(local), areaM2(of: clean) >= Flight3DLimits.minRingAreaM2 else {
                tally.tooSmall.append(volume.name)
                continue
            }
            usable.append(clean)
            tally.cleanedPoints += clean.count
            tally.largestCleaned = max(tally.largestCleaned, clean.count)
            guard let alone = Flight3DPolygon.merged(outer: clean, holes: []) else {
                XCTFail("ring refused \(what)")
                continue
            }
            let fill = Flight3DPolygon.triangulate(alone, expectedAreaM2: areaM2(of: clean))
            XCTAssertEqual(fill?.count, 3 * (alone.count - 2), "n - 2 triangles \(what)")
            tally.judged += assertFills(fill, polygon: alone, outer: alone, samples: 12, seed: seed, what)
            if let fill {
                tally.filledRings += 1
                tally.triangleCount += fill.count / 3
            }
        }
        return usable
    }

    /// Cuts the holes into the outer ring (`rings` is outer first, then holes) and checks that the fill is
    /// the outer ring less the holes: by area, by cover, and by the gate refusing the outer ring's own area.
    private func fillWithHoles(_ rings: [[F3Point2]], seed: UInt64, _ what: String, into tally: inout TableTally) {
        guard let outer = rings.first else { return XCTFail("no outer ring \(what)") }
        let holes = Array(rings.dropFirst())
        let expected = areaM2(of: outer, less: holes)
        XCTAssertGreaterThan(expected, 0, what)
        XCTAssertTrue(holes.allSatisfy { hole in hole.allSatisfy { Flight3DPolygon.contains($0, ring: outer) } },
                      "the holes lie inside the outer ring \(what)")
        guard let merged = Flight3DPolygon.merged(outer: outer, holes: holes) else { return XCTFail("no bridge \(what)") }
        tally.largestMerged = max(tally.largestMerged, merged.count)
        XCTAssertEqual(Flight3DPolygon.signedAreaM2(merged), expected, accuracy: expected * 1e-9, what)
        let fill = Flight3DPolygon.triangulate(merged, expectedAreaM2: expected)
        XCTAssertEqual(fill?.count, 3 * (merged.count - 2), "n - 2 triangles, holes cut in \(what)")
        assertFills(fill, polygon: merged, outer: outer, holes: holes, samples: 4_000, seed: seed, what)
        XCTAssertNil(Flight3DPolygon.triangulate(merged, expectedAreaM2: areaM2(of: outer)), "the hole is not filled in \(what)")
    }

    /// Every ring of the bundled airspace table, in the local frame of a scene anchored ON the volume and
    /// again in one anchored about 45 NM away (the far edge of the airspace radius), because the aircraft
    /// can be anywhere in between and the answer must not depend on where.
    ///
    /// ⚠️ These numbers are pinned. If one differs after a data cycle, measure, and change the pin in the
    /// same commit as the data; if one differs with the data unchanged, the geometry code has changed its
    /// answer for a real airspace and that is a bug until shown otherwise.
    func testRealAirspaceCounts() throws {
        let volumes = try Flight3DTestSupport.allAirspace()
        XCTAssertEqual(volumes.count, 2_835, "features")
        XCTAssertEqual(volumes.reduce(0) { $0 + $1.rings.count }, 2_839, "rings")
        XCTAssertEqual(volumes.flatMap(\.rings).map(\.count).max(), 234, "largest ring, its closing duplicate included")
        XCTAssertLessThan(234, Flight3DLimits.maxRingVertices)

        let anchors: [(offset: F3Coord, place: String)] = [
            (F3Coord(latDeg: 0, lonDeg: 0), "anchored on the volume"),
            (F3Coord(latDeg: -0.5, lonDeg: 0.75), "anchored 45 NM away"),
        ]
        for anchor in anchors {
            let place = anchor.place
            var tally = TableTally()
            for (index, volume) in volumes.enumerated() {
                let what = "(\(volume.id) \(volume.name), \(place))"
                let usable = fillEachRing(of: volume, anchorOffset: anchor.offset, seed: UInt64(index), what, into: &tally)
                guard volume.rings.count > 1 else { continue }
                tally.withHoles.append(volume.name)
                XCTAssertEqual(usable.count, volume.rings.count, "every ring of a volume with a hole is usable \(what)")
                if usable.count == volume.rings.count { fillWithHoles(usable, seed: UInt64(index), what, into: &tally) }
            }
            XCTAssertEqual(tally.tooSmall.sorted(), ["R-5305A", "R-5305A", "WALKER LOW MOA", "WALKER LOW MOA"],
                           "rings with no shape or under minRingAreaM2, \(place)")
            XCTAssertEqual(tally.filledRings, 2_835, "every other ring is filled through the area gate, \(place)")
            XCTAssertEqual(tally.withHoles.sorted(),
                           ["KANSAS CITY CLASS B", "KANSAS CITY CLASS B", "POWDER RIVER 1D LOW MOA", "R-7201A"],
                           "volumes with a hole, \(place)")
            XCTAssertEqual(tally.largestCleaned, 233, "largest ring once cleaned, \(place)")
            XCTAssertEqual(tally.largestMerged, 188, "largest ring with its hole cut in (Powder River 1D Low), \(place)")
            XCTAssertEqual(tally.cleanedPoints, 48_763, "points left of 51,801 once the rings are cleaned, \(place)")
            XCTAssertEqual(tally.triangleCount, 43_093, "triangles, two fewer than points for each ring, \(place)")
            XCTAssertGreaterThan(tally.judged, 30_000, "the cover check judged nearly all of its \(12 * 2_835) points, \(place)")
        }
    }
}
