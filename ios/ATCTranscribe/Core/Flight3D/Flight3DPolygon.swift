import Foundation

/// Ring geometry for airspace footprints: tidy a ring, cut its holes in, fill it with triangles.
///
/// Points are metres in the local frame of one scene epoch (x east, y north).
///
/// The fill is the one part of an airspace volume that can be wrong without looking wrong: a triangle laid
/// across a notch paints airspace where there is none, in the same faint colour as the rest. So the fill is
/// never trusted on its own word. `triangulate` answers only when its triangles add up to the area the ring
/// is known to have; every other outcome is nil, and the airspace builder then draws walls and rims with no
/// cap. A missing cap is visible and harmless, a wrong one is neither.
enum Flight3DPolygon {
    /// A point this close to an edge is on it. Far below any size the picture can show, far above the rounding
    /// of a coordinate 100 km from the anchor.
    private static let edgeToleranceM = 1.0e-6

    /// Two ring points closer than this are one point. No airspace boundary has a feature this small, and
    /// published rings do repeat a point (the closing one always, others after rounding).
    private static let minSpacingM = 1.0
    /// A corner whose triangle with its two neighbours is smaller than this is not a corner: it is a point on
    /// a straight run, or the tip of a spike that goes out and comes back along itself.
    private static let minCornerAreaM2 = 1.0
    /// An ear must be larger than this to be cut. It keeps rounding noise from passing for a triangle; a
    /// real corner of a cleaned ring is a million times larger.
    private static let minEarAreaM2 = 1.0e-6

    /// Drops the closing duplicate, points within 1 m of the previous one and zero-area spikes. nil below 3 points.
    ///
    /// The order and the winding of the points that stay are unchanged. A point is judged against the points
    /// KEPT before it, not against its neighbours in the input: a gentle curve of closely spaced points is
    /// thinned, but it cannot be straightened one point at a time, because each drop is measured from the
    /// outline as it then stands. nil also for a ring with a non-finite point (asserted); the caller counts
    /// either as a ring it could not draw.
    static func cleaned(_ ring: [F3Point2]) -> [F3Point2]? {
        let finite = isFinite(ring)
        assert(finite, "a non-finite point must not reach the core")
        guard finite, ring.count >= 3 else { return nil }
        var kept: [F3Point2] = []
        kept.reserveCapacity(ring.count)
        for point in ring { appendCleaning(point, to: &kept) }
        // The chain built above is open and the ring is closed: the same rules are now applied across the
        // join, from both sides, until the first and the last point pass them. Each turn drops one point or
        // stops, so the number of kept points bounds the loop.
        var head = 0
        for _ in 0 ..< kept.count {
            guard kept.count - head >= 3 else { break }
            let first = kept[head], last = kept[kept.count - 1]
            let lastIsNoCorner = distanceSquared(last, first) < minSpacingM * minSpacingM
                || cornerAreaM2(kept[kept.count - 2], last, first) < minCornerAreaM2
            if lastIsNoCorner { kept.removeLast(); continue }
            if cornerAreaM2(last, first, kept[head + 1]) < minCornerAreaM2 { head += 1; continue }
            break
        }
        guard kept.count - head >= 3 else { return nil }
        let out = Array(kept[head...])
        assert(out.count >= 3 && out.count <= ring.count, "cleaning only ever drops points")
        return out
    }

    /// > 0 = counter-clockwise with x east, y north.
    ///
    /// Shoelace about the first vertex rather than the origin: a ring 100 km from the anchor would otherwise
    /// lose its small area in the difference of two huge products. Fewer than 3 points have no area (0).
    /// A non-finite point is asserted and gives 0, which callers already treat as "no ring".
    static func signedAreaM2(_ ring: [F3Point2]) -> Double {
        assert(ring.allSatisfy { $0.x.isFinite && $0.y.isFinite }, "a non-finite point must not reach the core")
        guard let origin = ring.first, ring.count >= 3 else { return 0 }
        var twice = 0.0
        var previous = F3Point2(x: 0, y: 0)
        for vertex in ring.dropFirst() {
            let current = F3Point2(x: vertex.x - origin.x, y: vertex.y - origin.y)
            twice += previous.x * current.y - current.x * previous.y
            previous = current
        }
        assert(twice.isFinite, "a ring of finite points has a finite area")
        guard twice.isFinite else { return 0 }
        return twice / 2
    }

    /// Even-odd ray cast toward +x. A point on an edge or a vertex counts as inside, so a cell whose centre
    /// lies exactly on an airspace boundary is still counted under it (the outer envelope). A ring that
    /// repeats its first point at the end is accepted. Fewer than 3 points contain nothing.
    static func contains(_ p: F3Point2, ring: [F3Point2]) -> Bool {
        assert(p.x.isFinite && p.y.isFinite, "a non-finite point must not reach the core")
        guard ring.count >= 3, p.x.isFinite, p.y.isFinite, var a = ring.last else { return false }
        var inside = false
        for b in ring {
            if isOnSegment(p, a, b) { return true }
            if (a.y > p.y) != (b.y > p.y) {
                let crossingX = a.x + (p.y - a.y) / (b.y - a.y) * (b.x - a.x)
                assert(crossingX.isFinite, "the edge straddles the ray, so it is not horizontal")
                if crossingX > p.x { inside.toggle() }
            }
            a = b
        }
        return inside
    }

    /// Outer ring made counter-clockwise, holes clockwise and bridged in. nil when a bridge cannot be found.
    ///
    /// The answer is ONE ring that walks the outer boundary, steps across a bridge to a hole, walks the hole
    /// and steps back, so a bridge's two ends each appear twice (`... P, M, hole..., M, P ...`). Holes are
    /// joined largest x first, each from its largest-x vertex M to the nearest vertex P at or east of it that
    /// M can see; in that order no hole still waiting can stand between M and the ring. A hole with fewer
    /// than 3 points or no area cuts nothing and is left out.
    ///
    /// nil also when the outer ring has fewer than 3 points or no area, and for a hole that is not inside the
    /// ring (nothing it can see opens toward it). The caller draws walls only.
    static func merged(outer: [F3Point2], holes: [[F3Point2]]) -> [F3Point2]? {
        let finite = isFinite(outer) && holes.allSatisfy { isFinite($0) }
        assert(finite, "a non-finite point must not reach the core")
        let outerAreaM2 = finite ? signedAreaM2(outer) : 0
        guard finite, outer.count >= 3, outerAreaM2 != 0 else { return nil }
        var ring = outerAreaM2 < 0 ? Array(outer.reversed()) : outer
        let waiting = bridgeOrder(holes)
        for k in waiting.indices {
            let hole = waiting[k]
            guard let start = hole.first,
                  let at = bridgeIndex(from: start, into: ring, around: waiting[k...]) else { return nil }
            var joined: [F3Point2] = []
            joined.reserveCapacity(ring.count + hole.count + 2)
            joined.append(contentsOf: ring[...at])
            joined.append(contentsOf: hole)
            joined.append(start)
            joined.append(ring[at])
            joined.append(contentsOf: ring[(at + 1)...])
            ring = joined
        }
        assert(ring.count == outer.count + waiting.reduce(0) { $0 + $1.count + 2 },
               "every hole adds its own points and the two ends of its bridge once more")
        return ring
    }

    /// Iterative ear clipping with the INCLUSIVE in-triangle test. Returns index triples (counter-clockwise) into
    /// `polygon`, or nil when it cannot finish within 2 n^2 steps or the triangle areas do not sum to
    /// `expectedAreaM2` within Flight3DLimits.areaGateRelative. nil means: draw walls only.
    ///
    /// `polygon` is counter-clockwise, as `merged` leaves it; a clockwise one has no ear and gives nil.
    /// `expectedAreaM2` is the area the caller knows independently (outer ring minus holes, by shoelace); one
    /// that is not a positive number gives nil.
    ///
    /// ⚠️ The test must stay inclusive: a vertex lying ON a candidate triangle blocks it. With the usual
    /// strict test an ear whose far side passes through another vertex is cut, and what is left touches
    /// itself there; the next cut can then cover a notch that is outside the ring. The only vertices let
    /// through are those at exactly the coordinates of the ear's own corners, which is what the two ends of
    /// a bridge are.
    static func triangulate(_ polygon: [F3Point2], expectedAreaM2: Double) -> [Int]? {
        let finite = isFinite(polygon)
        assert(finite, "a non-finite point must not reach the core")
        guard finite, polygon.count >= 3, expectedAreaM2 > 0, expectedAreaM2.isFinite else { return nil }
        var clipper = EarClipper(polygon)
        guard clipper.run() else { return nil }
        let withinGate = abs(clipper.areaM2 - expectedAreaM2) <= Flight3DLimits.areaGateRelative * expectedAreaM2
        guard withinGate else { return nil }
        let triangles = clipper.triangles
        assert(triangles.count % 3 == 0 && triangles.count <= 3 * (polygon.count - 2),
               "n vertices make at most n - 2 triangles")
        assert(triangles.allSatisfy { $0 >= 0 && $0 < polygon.count }, "every index names a polygon vertex")
        return triangles
    }

    // MARK: - Cleaning

    /// Adds `point` to the open chain `kept` unless it repeats the last kept point. Before that, every kept
    /// point the new one shows to be no corner is taken back: after a spike's tip has gone, the point that
    /// returns from it lands on the point that left for it and is dropped as a repeat.
    private static func appendCleaning(_ point: F3Point2, to kept: inout [F3Point2]) {
        // Each turn takes one kept point back or stops, so the chain's length bounds the loop.
        for _ in 0 ..< kept.count {
            guard let last = kept.last else { break }
            if distanceSquared(last, point) < minSpacingM * minSpacingM { return }
            guard kept.count >= 2, cornerAreaM2(kept[kept.count - 2], last, point) < minCornerAreaM2 else { break }
            kept.removeLast()
        }
        kept.append(point)
    }

    // MARK: - Bridging

    /// The holes that cut something, each clockwise and turned to start at its largest-x vertex, the hole
    /// reaching farthest east first (equal reach: input order, so the answer does not depend on the sort).
    private static func bridgeOrder(_ holes: [[F3Point2]]) -> [[F3Point2]] {
        var turned: [[F3Point2]] = []
        turned.reserveCapacity(holes.count)
        for hole in holes {
            let areaM2 = signedAreaM2(hole)
            guard hole.count >= 3, areaM2 != 0 else { continue }
            let clockwise = areaM2 > 0 ? Array(hole.reversed()) : hole
            var start = 0
            for i in clockwise.indices where clockwise[i].x > clockwise[start].x { start = i }
            turned.append(Array(clockwise[start...]) + Array(clockwise[..<start]))
        }
        let ordered = turned.enumerated().sorted { a, b in
            guard let ax = a.element.first?.x, let bx = b.element.first?.x else { return a.offset < b.offset }
            return ax != bx ? ax > bx : a.offset < b.offset
        }.map(\.element)
        assert(ordered.count <= holes.count && ordered.allSatisfy { $0.count >= 3 }, "a hole that is joined has a shape")
        return ordered
    }

    /// The index in `ring` of the vertex a hole's start `m` is bridged to: the nearest one at or east of `m`
    /// whose corner opens toward `m` and whose segment to `m` crosses no edge of the ring or of a hole in
    /// `holes` (the hole itself and those still waiting). At most `ring.count` candidates; nil when none works.
    ///
    /// The corner test is what tells the two copies of an earlier bridge's end apart: both are at the same
    /// place and only one of them faces `m`. It also refuses a hole that lies outside the ring.
    private static func bridgeIndex(from m: F3Point2, into ring: [F3Point2], around holes: ArraySlice<[F3Point2]>) -> Int? {
        assert(ring.count >= 3, "holes are bridged into a ring")
        guard ring.count >= 3 else { return nil }
        var candidates: [(index: Int, distanceSquared: Double)] = []
        for i in ring.indices where ring[i].x >= m.x {
            candidates.append((i, distanceSquared(m, ring[i])))
        }
        candidates.sort { a, b in
            a.distanceSquared != b.distanceSquared ? a.distanceSquared < b.distanceSquared : a.index < b.index
        }
        assert(candidates.count <= ring.count, "each ring vertex is a candidate at most once")
        for candidate in candidates {
            let p = ring[candidate.index]
            guard cornerOpens(toward: m, ring: ring, at: candidate.index) else { continue }
            if crossesAnEdge(m, p, of: ring) { continue }
            if holes.contains(where: { crossesAnEdge(m, p, of: $0) }) { continue }
            return candidate.index
        }
        return nil
    }

    /// True when `m` lies strictly inside the interior angle of the counter-clockwise `ring` at vertex `i`:
    /// a bridge to `m` then leaves that corner into the ring, not along an edge and not to the outside.
    private static func cornerOpens(toward m: F3Point2, ring: [F3Point2], at i: Int) -> Bool {
        let n = ring.count
        assert(n >= 3 && i >= 0 && i < n, "a corner of a ring")
        guard n >= 3, i >= 0, i < n else { return false }
        let a = ring[(i + n - 1) % n], p = ring[i], c = ring[(i + 1) % n]
        let leftOfArrival = turn(a, p, m) > 0, leftOfDeparture = turn(p, c, m) > 0
        // A convex corner's inside is left of both edges; a reflex corner's is everything but right of both.
        return turn(a, p, c) >= 0 ? (leftOfArrival && leftOfDeparture) : (leftOfArrival || leftOfDeparture)
    }

    private static func crossesAnEdge(_ m: F3Point2, _ p: F3Point2, of ring: [F3Point2]) -> Bool {
        guard var a = ring.last else { return false }
        for b in ring {
            if segmentsCross(m, p, a, b) { return true }
            a = b
        }
        return false
    }

    /// True when the segments m-p and a-b meet anywhere but at an end point they share. A clean crossing
    /// counts, and so does an end of one lying on the other: a bridge that grazes a vertex would leave two
    /// triangles meeting only at that point, so it is refused like a crossing.
    private static func segmentsCross(_ m: F3Point2, _ p: F3Point2, _ a: F3Point2, _ b: F3Point2) -> Bool {
        let aSide = turn(m, p, a), bSide = turn(m, p, b)
        let mSide = turn(a, b, m), pSide = turn(a, b, p)
        let edgeStraddles = (aSide > 0 && bSide < 0) || (aSide < 0 && bSide > 0)
        let bridgeStraddles = (mSide > 0 && pSide < 0) || (mSide < 0 && pSide > 0)
        if edgeStraddles && bridgeStraddles { return true }
        if a != m && a != p && isOnSegment(a, m, p) { return true }
        if b != m && b != p && isOnSegment(b, m, p) { return true }
        if m != a && m != b && isOnSegment(m, a, b) { return true }
        if p != a && p != b && isOnSegment(p, a, b) { return true }
        return false
    }

    // MARK: - Ear clipping

    /// One run of ear clipping: the ring as a doubly linked list of indices, so that cutting an ear is two
    /// writes and the vertices keep the indices the caller knows them by.
    private struct EarClipper {
        let polygon: [F3Point2]
        var previous: [Int]
        var next: [Int]
        var remaining: Int
        var triangles: [Int] = []
        var areaM2 = 0.0

        init(_ polygon: [F3Point2]) {
            let n = polygon.count
            assert(n >= 3, "fewer than three points are refused before this")
            self.polygon = polygon
            previous = (0 ..< n).map { ($0 + n - 1) % max(n, 1) }
            next = (0 ..< n).map { ($0 + 1) % max(n, 1) }
            remaining = n
            triangles.reserveCapacity(3 * max(n - 2, 0))
        }

        /// Cuts ears until three vertices are left and closes with those. False when a whole lap of the ring
        /// finds no ear, when the step cap is reached, or when the last three turn clockwise: each means the
        /// outline crosses itself or is wound the wrong way, and no fill should be drawn from it.
        ///
        /// After a cut the search moves on past the ear's far corner instead of staying beside it, which
        /// spreads the cuts round the ring rather than fanning every triangle out of one vertex.
        mutating func run() -> Bool {
            let n = polygon.count
            guard n >= 3 else { return false }
            var current = 0, misses = 0
            // A cut removes a vertex and a lap without one ends the run, so n * n steps are already enough
            // for any input; the cap is the contract's and makes the bound explicit.
            for _ in 0 ..< 2 * n * n {
                guard remaining > 3 else { break }
                let a = previous[current], c = next[current]
                if let earM2 = earAreaM2(at: current) {
                    triangles.append(a); triangles.append(current); triangles.append(c)
                    areaM2 += earM2
                    next[a] = c
                    previous[c] = a
                    remaining -= 1
                    misses = 0
                    current = next[c]
                } else {
                    misses += 1
                    guard misses < remaining else { return false }
                    current = c
                }
            }
            guard remaining == 3 else { return false }
            let a = previous[current], c = next[current]
            let lastM2 = Flight3DPolygon.turn(polygon[a], polygon[current], polygon[c]) / 2
            // A last triangle with no area is the two sides of a bridge lying on each other: nothing to add.
            guard lastM2 >= -Flight3DPolygon.minEarAreaM2 else { return false }
            if lastM2 > Flight3DPolygon.minEarAreaM2 {
                triangles.append(a); triangles.append(current); triangles.append(c)
                areaM2 += lastM2
            }
            assert(areaM2 >= 0 && triangles.count <= 3 * (n - 2), "ears are counter-clockwise, one per vertex cut")
            return true
        }

        /// The area of the triangle at `tip` when it is an ear, else nil. An ear is counter-clockwise, larger
        /// than `minEarAreaM2`, and has no other vertex still in the ring inside it or on its boundary, apart
        /// from vertices at exactly the coordinates of its own corners.
        func earAreaM2(at tip: Int) -> Double? {
            let first = previous[tip], last = next[tip]
            let a = polygon[first], b = polygon[tip], c = polygon[last]
            let earM2 = Flight3DPolygon.turn(a, b, c) / 2
            guard earM2 > Flight3DPolygon.minEarAreaM2 else { return nil }
            var other = next[last]
            // Walks the vertices still linked, from the one after the ear round to the one before it.
            for _ in 0 ..< remaining {
                guard other != first else { break }
                let p = polygon[other]
                let isOwnCorner = p == a || p == b || p == c
                if !isOwnCorner && Flight3DPolygon.isInsideOrOn(p, a, b, c) { return nil }
                other = next[other]
            }
            return earM2
        }
    }

    // MARK: - Shared arithmetic

    /// Twice the signed area of a-b-c: > 0 when c is left of the direction a to b. Differences are taken
    /// from `a` first, so the rounding is that of the triangle's own size, not of its distance from the anchor.
    private static func turn(_ a: F3Point2, _ b: F3Point2, _ c: F3Point2) -> Double {
        (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
    }

    private static func cornerAreaM2(_ a: F3Point2, _ b: F3Point2, _ c: F3Point2) -> Double {
        abs(turn(a, b, c)) / 2
    }

    private static func distanceSquared(_ a: F3Point2, _ b: F3Point2) -> Double {
        (b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y)
    }

    /// Inside the counter-clockwise triangle a-b-c or on its boundary.
    private static func isInsideOrOn(_ p: F3Point2, _ a: F3Point2, _ b: F3Point2, _ c: F3Point2) -> Bool {
        turn(a, b, p) >= 0 && turn(b, c, p) >= 0 && turn(c, a, p) >= 0
    }

    private static func isFinite(_ ring: [F3Point2]) -> Bool {
        ring.allSatisfy { $0.x.isFinite && $0.y.isFinite }
    }

    /// Within `edgeToleranceM` of the segment a-b, ends included.
    private static func isOnSegment(_ p: F3Point2, _ a: F3Point2, _ b: F3Point2) -> Bool {
        let abX = b.x - a.x, abY = b.y - a.y
        let apX = p.x - a.x, apY = p.y - a.y
        let lengthSquared = abX * abX + abY * abY
        guard lengthSquared > edgeToleranceM * edgeToleranceM else {
            return apX * apX + apY * apY <= edgeToleranceM * edgeToleranceM
        }
        let length = lengthSquared.squareRoot()
        let offLine = abs(abX * apY - abY * apX) / length
        let along = (apX * abX + apY * abY) / length
        return offLine <= edgeToleranceM && along >= -edgeToleranceM && along <= length + edgeToleranceM
    }
}
