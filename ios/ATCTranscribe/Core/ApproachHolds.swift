import Foundation

/// A holding pattern that applies to the approach being flown, with the entry worked out for the
/// direction the aircraft is actually arriving from.
struct ApproachHold: Equatable, Identifiable {
    let pattern: HoldingPattern
    /// The published entry procedure for this arrival, or nil when it CANNOT be honestly computed —
    /// either the arrival direction is unknown (no previous fix and no present position) or the local
    /// magnetic variation is unknown (great-circle tracks are TRUE, published courses MAGNETIC;
    /// comparing them without the local variation can cross a sector boundary). Never invented.
    let entry: HoldingPattern.Entry?
    /// Where the arrival course was measured FROM, so the card can say why the entry is what it is.
    let arrivingFrom: String
    /// The local magnetic variation used (east positive), or nil when no published value was available
    /// near the fix — the card then says the entry is unavailable rather than guessing.
    let magneticVariation: Double?

    var id: String { pattern.id }
    var isSkippable: Bool { pattern.kind.isRoutinelySkipped }

    /// One line for the UI: what to fly, and why.
    var summary: String {
        let dir = pattern.turn == .right ? "right" : "left"
        let base = String(format: "Hold at %@ — %@ turns, inbound %03.0f°",
                          pattern.fix, dir, pattern.inboundCourseMag)
        guard let entry else { return base + " · entry depends on arrival direction" }
        return base + " · \(entry.label.lowercased()) from \(arrivingFrom)"
    }
}

/// Resolves which published holds apply to an approach, and how to enter each one.
///
/// Two holds can appear on one approach and they are used at opposite ends of it:
///
///   * The **hold in lieu of procedure turn** (HILPT) — an `HF` leg that OPENS the row at an IAF. It
///     is a course reversal, flown only when the aircraft needs to lose the arrival direction. Arrive
///     on a NoPT transition, get a straight-in clearance, or take radar vectors and it is omitted —
///     which is most of the time, so this one is offered as skippable.
///   * The **missed-approach hold** — an `HM` (or `HA`) leg that CLOSES the missed approach. It is the
///     published termination of the go-around and is not dropped by default.
///
/// The entry is computed from where the aircraft is coming FROM, which differs per hold: the HILPT is
/// entered from the aircraft's present position (or the fix preceding it in the transition), while the
/// missed-approach hold is entered from the preceding missed-approach fix. Getting that backwards
/// would name a plausible-looking but wrong entry, so each is resolved against its own predecessor.
/// Where the missed approach publishes the course into the hold fix, that course IS the arrival.
enum ApproachHolds {

    /// The holds on one approach, resolved against `arrivingFrom` (typically the aircraft's present
    /// position at activation). Legs are supplied by the caller so this stays pure and testable.
    ///
    /// `missedSeqs` marks which legs belong to the missed-approach segment — the same split the rest
    /// of the activation path uses, passed in rather than re-derived so the two can never disagree.
    /// `variation` supplies the LOCAL magnetic variation at a coordinate (east positive), or nil when
    /// unknown. It is a parameter — not a lookup baked in here — so the resolver stays pure and tests
    /// exercise both the known and unknown cases explicitly. Production passes `MagneticVariation.at`.
    static func resolve(legs: [CIFPLeg], missedSeqs: Set<Int>,
                        arrivingFrom: Coord?, arrivingFromLabel: String = "present position",
                        variation: (Coord) -> Double?, field: Coord? = nil,
                        runways: [CIFPRunway] = []) -> [ApproachHold] {
        var out: [ApproachHold] = []
        for (i, leg) in legs.enumerated() {
            assert(i <= 4096, "resolve: leg bound")
            let isMissed = missedSeqs.contains(leg.seq)
            let kind = HoldingPattern.kind(legType: leg.legType, isMissedApproachSegment: isMissed)
            guard let pattern = HoldingPattern(leg: leg, kind: kind) else { continue }
            // The same geometry guard the drawn route applies, and it matters MORE here. A hold leg
            // carries both a course and a turn direction, so a mis-resolved fix still produces a
            // perfectly well-formed racetrack — drawn with a confident card naming its entry — at a
            // coordinate that has nothing to do with the airport. 19 of the 66 legs that resolve to the
            // wrong navaid are holds; activating KRUQ's ILS RWY 20 drew its missed-approach hold, the
            // termination of the go-around, 942 NM away in Texas.
            guard ProcedureRoute.isPlausibleApproachLeg(pattern.coord, field: field) else {
                NSLog("Obelisk: REFUSED implausible hold at %@ (%.4f, %.4f)",
                      pattern.fix, pattern.coord.lat, pattern.coord.lon)
                continue
            }

            // Entry needs an arrival AND the local variation; missing either yields nil, never 0.
            let localVar = variation(pattern.coord)
            let arrival = isMissed
                ? missedArrival(at: i, in: legs, missedSeqs: missedSeqs, runways: runways)
                : previousFix(before: i, in: legs).map { .from($0.coord, $0.fix) }
                    ?? arrivingFrom.map { .from($0, arrivingFromLabel) }
            var entry: HoldingPattern.Entry?
            var label = isMissed ? "the missed approach" : arrivingFromLabel
            switch arrival {
            case .course(let magnetic)?:                          // both courses magnetic: no variation needed
                entry = pattern.entry(arrivingOn: magnetic)
                label = String(format: "published course %03.0f°", magnetic)
            case .from(let origin, let name)?:
                if let localVar { entry = pattern.entry(arrivingFrom: origin, magneticVariation: localVar) }
                label = name
            case nil: break
            }
            out.append(ApproachHold(pattern: pattern, entry: entry, arrivingFrom: label,
                                    magneticVariation: localVar))
        }
        return out
    }

    private enum Arrival { case course(Double), from(Coord, String) }

    /// How a missed-approach hold is reached: the published course of the leg that ends at its fix, else the
    /// last missed-approach fix or the missed-approach point itself. Runway and heading legs carry no position,
    /// so a plain look back lands on a final-approach fix, on the far side of the runway, and names the wrong
    /// entry. nil when the record gives none of these.
    private static func missedArrival(at i: Int, in legs: [CIFPLeg], missedSeqs: Set<Int>,
                                      runways: [CIFPRunway]) -> Arrival? {
        guard i > 0 else { return nil }
        let feeder = legs[i - 1]
        if feeder.fix == legs[i].fix, missedSeqs.contains(feeder.seq), let course = feeder.course,
           ["CF", "TF"].contains(feeder.legType.uppercased()) { return .course(course) }
        for leg in legs[..<i].reversed().prefix(4096) where leg.fix != legs[i].fix && !leg.fix.isEmpty {   // bounded (rule 2)
            let runway = CIFP.isRunwayPseudoFix(leg.fix)
            let threshold = runway ? runways.first { $0.designator.uppercased() == leg.fix.uppercased() }?.coord : nil
            if missedSeqs.contains(leg.seq) || runway || leg.role == .missedApproachPoint {
                if let c = leg.coord ?? threshold { return .from(c, leg.fix) }
            }
            // Nothing before the missed-approach point is part of the missed approach.
            if !missedSeqs.contains(leg.seq) { return nil }
        }
        return nil
    }

    /// The nearest earlier leg that carries a usable position and is not the hold fix repeated.
    private static func previousFix(before i: Int, in legs: [CIFPLeg]) -> (fix: String, coord: Coord)? {
        var j = i - 1
        while j >= 0 {                                            // bounded by the leg list (rule 2)
            assert(j < 4096, "previousFix: scan bound")
            let leg = legs[j]
            if let c = leg.coord, !leg.fix.isEmpty, leg.fix != legs[i].fix { return (leg.fix, c) }
            j -= 1
        }
        return nil
    }

    /// The holds that actually apply to a join, filtered by how the aircraft is getting onto the
    /// approach.
    ///
    /// Radar vectors put the aircraft on final with no course reversal, so a HILPT is dropped for a
    /// vectors join — offering one would invite a pilot to fly a reversal ATC never cleared. The
    /// missed-approach hold survives either way: a go-around from a vectored approach ends in the
    /// same published hold.
    ///
    /// Shared deliberately. BOTH paths that build an `ActiveApproach` — hand-activation and the
    /// ATC-cleared clearance — filter through this one function, so "which holds apply" cannot be
    /// decided two different ways.
    static func applicable(_ holds: [ApproachHold], joinIsVectors: Bool) -> [ApproachHold] {
        joinIsVectors ? holds.filter { $0.pattern.kind != .holdInLieuOfProcedureTurn } : holds
    }

    /// The course-reversal hold to offer at activation, if the approach publishes one AND the chosen
    /// entry actually flies it.
    ///
    /// Radar vectors put the aircraft on final with no course reversal at all, so a HILPT is not
    /// offered for a vectors join — presenting one there would invite a pilot to fly a reversal ATC
    /// did not clear. A transition/IAF join may or may not need it, which is exactly why it is a
    /// choice rather than an assumption.
    static func courseReversal(in holds: [ApproachHold], joinIsVectors: Bool) -> ApproachHold? {
        guard !joinIsVectors else { return nil }
        return holds.first { $0.pattern.kind == .holdInLieuOfProcedureTurn }
    }

    /// The published hold that ends the missed approach, if any.
    static func missedApproachHold(in holds: [ApproachHold]) -> ApproachHold? {
        holds.first { $0.pattern.kind == .missedApproach || $0.pattern.kind == .holdToAltitude }
    }
}
