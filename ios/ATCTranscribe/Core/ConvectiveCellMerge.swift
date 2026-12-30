import Foundation

/// Combines the four convective sources into one list, dropping a cell only when a bigger report already
/// covers it.
///
/// # The problem this solves
///
/// On an active afternoon the same storm can appear four times: inside a Convective SIGMET area, inside
/// a CWA, inside a Severe Thunderstorm Warning, and as an MRMS echo-top component. Published as-is the
/// pilot gets a banner reading "Entering Convective SIGMET 7C in 8 min (+3 more)" where all four are the
/// same weather — which is both noise and, worse, hides a genuinely separate second storm behind the
/// "+3 more".
///
/// So a report or echo that adds nothing is folded into the bigger area it sits in, and everything else is
/// left alone.
///
/// # The rule
///
/// **A cell is folded away only when the kept cell already warns about everything it would.** It must lie
/// inside the kept outline, both moved to the same moment, and stay inside for as long as the alert looks
/// ahead. When in doubt both are kept: an extra line on the banner costs less than a missing storm.
///
/// **The kept cell's outline, motion and times are never touched.** Swapping in another report's outline put
/// it on the wrong clock and drew it miles from the storm. Only the numbers change, toward warning: tops take
/// the higher, bases the lower, severity the greater.
///
/// **An unknown is not filled in from another report.** A warning states no tops, so it alerts at every
/// altitude. A radar top measured over one part of it says nothing about the rest, so both are kept.
///
/// **Wind at the top counts too.** The alert asks for more room above a top with a strong wind over it, so a cell
/// that needs more room than the kept one would is kept.
///
/// Identity goes to the higher-ranked source (`ConvectiveSource.rank`): a name the pilot can look up and
/// hear a controller use. A smaller report never takes a larger, lower-ranked one in; both stay.
///
/// ⚠️ A TORNADO WARNING NEVER MERGES, not even with another tornado warning. It stays a cell of its own, with
/// its own name, outline and dismissal. Losing it costs more than one extra cell.
///
/// Pure: no clock of its own beyond what it is handed, no network, no actor.
enum ConvectiveCellMerge {

    /// How far inside the kept outline a cell must lie even when nothing moves. Covers rounding.
    static let marginNm = 0.5

    /// Fold the sources into one list, worst-topped first. `now` must be the instant the alert uses, since
    /// every outline is compared where its own motion has carried it by then. `topWindKt` must be the wind the
    /// alert uses.
    static func merge(_ cells: [ConvectiveCell], now: Date,
                      topWindKt: (ConvectiveCell) -> Double? = { _ in nil }) -> [ConvectiveCell] {
        assert(ConvectiveAlert.maxCells > 0, "ConvectiveCellMerge: cell cap must be positive")
        guard cells.count > 1 else { return cells }
        var kept: [ConvectiveCell] = []
        var rings: [[Coord]] = []                                        // where each kept cell is now
        kept.reserveCapacity(min(cells.count, ConvectiveAlert.maxCells))
        for candidate in containersFirst(cells).prefix(ConvectiveAlert.maxCells * 2) {   // bounded (rule 2)
            let ring = outline(candidate, at: now)
            let home = kept.indices.first {
                canFold(candidate, ring, into: kept[$0], rings[$0], now: now)
                    && keepsClearance(kept[$0], with: candidate, topWindKt)
            }
            if let home {
                kept[home] = enrich(kept[home], with: candidate)
            } else if kept.count < ConvectiveAlert.maxCells {
                kept.append(candidate)
                rings.append(ring)
            }
        }
        // Tallest first, unknown tops ahead of known ones: a cell whose top nobody measured is the one
        // the pilot can least afford to have pushed off the end of the banner.
        kept.sort { a, b in
            let ta = a.topsFtMSL, tb = b.topsFtMSL
            if (ta == nil) != (tb == nil) { return ta == nil }
            return (ta ?? 0) > (tb ?? 0)
        }
        return kept
    }

    /// Highest-ranked source first, and the larger area first within a source, so a cell is always offered
    /// to the ones that could hold it. The id settles ties, so feed order never matters.
    private static func containersFirst(_ cells: [ConvectiveCell]) -> [ConvectiveCell] {
        cells.map { (cell: $0, area: RadarCellFinder.areaNm2($0.polygon)) }
            .sorted { a, b in
                if a.cell.source.rank != b.cell.source.rank { return a.cell.source.rank > b.cell.source.rank }
                if a.area != b.area { return a.area > b.area }
                return a.cell.id < b.cell.id
            }
            .map(\.cell)
    }

    /// The outline where the alert and the map put it at `now`.
    private static func outline(_ cell: ConvectiveCell, at now: Date) -> [Coord] {
        ConvectiveAlert.advance(Array(cell.polygon.prefix(ConvectiveAlert.maxVertices)), of: cell,
                                byMinutes: ageMinutes(cell, now: now))
    }

    private static func ageMinutes(_ cell: ConvectiveCell, now: Date) -> Double {
        max(0, now.timeIntervalSince(cell.observedAt) / 60)
    }

    // MARK: may it go?

    /// May `other` disappear into `kept`? Only if `kept` already warns wherever `other` would.
    private static func canFold(_ other: ConvectiveCell, _ otherRing: [Coord],
                                into kept: ConvectiveCell, _ keptRing: [Coord], now: Date) -> Bool {
        if other.isTornadoWarning || kept.isTornadoWarning { return false }
        // An expired report must not speak for a live one, and is held still on the map once it is too old.
        guard now <= kept.validUntil, now <= other.validUntil else { return false }
        guard (kept.topsFtMSL == nil) == (other.topsFtMSL == nil) else { return false }
        guard velocity(kept) != nil || velocity(other) == nil else { return false }   // its motion would be lost
        guard let depth = depthInside(otherRing, of: keptRing) else { return false }
        return depth >= neededDepthNm(other, in: kept, now: now)
    }

    /// The lowest altitude the alert lets pass over the cell, or nil when it lets none.
    private static func clearAltitudeFt(_ cell: ConvectiveCell, _ topWindKt: (ConvectiveCell) -> Double?) -> Double? {
        cell.topsFtMSL.map { $0 + ConvectiveAlert.requiredClearanceFt(topWindKt: topWindKt(cell)) }
    }

    /// Once joined, does the alert still ask for as much room above the storm as it did for each of the two?
    private static func keepsClearance(_ kept: ConvectiveCell, with other: ConvectiveCell,
                                       _ topWindKt: (ConvectiveCell) -> Double?) -> Bool {
        guard let joined = clearAltitudeFt(enrich(kept, with: other), topWindKt) else { return true }
        return [kept, other].allSatisfy { (clearAltitudeFt($0, topWindKt) ?? .infinity) <= joined }
    }

    /// How deep inside `other` must lie. It may drift toward the edge while the alert looks ahead, and if its
    /// position is less certain than `kept`'s it is warned about from farther away.
    private static func neededDepthNm(_ other: ConvectiveCell, in kept: ConvectiveCell, now: Date) -> Double {
        let a = velocity(other) ?? (east: 0, north: 0), b = velocity(kept) ?? (east: 0, north: 0)
        let driftNm = hypot(a.east - b.east, a.north - b.north) * ConvectiveAlert.lookAheadMin / 60
        func extraDoubt(_ minutes: Double) -> Double {
            ConvectiveAlert.driftUncertaintyNm(other, ageMinutes: ageMinutes(other, now: now), projectedMinutes: minutes)
                - ConvectiveAlert.driftUncertaintyNm(kept, ageMinutes: ageMinutes(kept, now: now), projectedMinutes: minutes)
        }
        return marginNm + driftNm + max(0, extraDoubt(0), extraDoubt(ConvectiveAlert.lookAheadMin))
    }

    /// Knots east and north, or nil when the cell is drawn standing still.
    private static func velocity(_ cell: ConvectiveCell) -> (east: Double, north: Double)? {
        guard let kt = cell.motionKt, kt > 0, let toward = cell.movingTowardDeg else { return nil }
        let rad = toward * .pi / 180
        return (east: kt * sin(rad), north: kt * cos(rad))
    }

    // MARK: geometry

    /// The gap in NM between `inner` and the edge of `outer`, or nil when `inner` is not wholly inside.
    /// Edges are tested as well as corners: a shape can span a gap with every corner in the outer area.
    static func depthInside(_ inner: [Coord], of outer: [Coord]) -> Double? {
        guard inner.count >= 2, outer.count >= 3, inner.count <= ConvectiveAlert.maxVertices,
              outer.count <= ConvectiveAlert.maxVertices else { return nil }
        guard inner.allSatisfy({ Geo.pointInRing($0, outer) }) else { return nil }
        var gap = Double.greatestFiniteMagnitude
        for i in inner.indices {                                         // bounded by the guard (rule 2)
            let a = inner[i], b = inner[(i + 1) % inner.count]
            for j in outer.indices {                                     // bounded by the guard (rule 2)
                let c = outer[j], d = outer[(j + 1) % outer.count]
                if crosses(a, b, c, d) { return nil }
                gap = min(gap, HazardCorridor.distanceNm(from: a, toSegment: c, d),
                          HazardCorridor.distanceNm(from: c, toSegment: a, b))
            }
        }
        return gap
    }

    /// Do segments ab and cd cross? Touching counts, because then nothing is clearly inside.
    private static func crosses(_ a: Coord, _ b: Coord, _ c: Coord, _ d: Coord) -> Bool {
        func side(_ p: Coord, _ q: Coord, _ r: Coord) -> Double {
            (q.lon - p.lon) * (r.lat - p.lat) - (q.lat - p.lat) * (r.lon - p.lon)
        }
        return side(a, b, c) * side(a, b, d) <= 0 && side(c, d, a) * side(c, d, b) <= 0
    }

    /// Take the more cautious number of each pair, and nothing else.
    private static func enrich(_ winner: ConvectiveCell, with other: ConvectiveCell) -> ConvectiveCell {
        assert(winner.source.rank >= other.source.rank, "ConvectiveCellMerge: identity must win on rank")
        var out = winner
        if let a = winner.topsFtMSL, let b = other.topsFtMSL { out.topsFtMSL = max(a, b) }
        // nil base means the surface, which is already the lowest.
        if let a = winner.baseFtMSL { out.baseFtMSL = other.baseFtMSL.map { min(a, $0) } }
        if let b = other.severity { out.severity = max(winner.severity ?? b, b) }
        return out
    }
}
